#!/usr/bin/env python3
"""A VMMap-style breakdown of one Windows process's memory by region type and owner, from outside the process.

    python scripts/memory-regions.py PID [--json FILE] [--gc-heap-mb N] [--gpu] [--top N]

Nothing is injected and the process is never suspended: the script reads the address space (VirtualQueryEx), the
working set (QueryWorkingSet), the loaded modules (EnumProcessModulesEx), mapped file names (GetMappedFileNameW),
each thread's TEB (stack bounds, start address, description) and the PEB's heap list, with ReadProcessMemory.

Every committed region is put in one bucket:
  image <module>       a module's pages; `private` is its writable and copy-on-write pages (charged as commit)
  mapped <file>        a mapped file; `mapped (no file)` is a pagefile-backed section (shared memory, GPU allocations
                       the driver maps into the process)
  stack <thread>       a thread's stack (reserved size and the committed part), named by the module its thread started in
  heap <handle>        an NT heap segment (the 0xffeeffee segment signature at the region's start names its heap);
                       `heap ... large block` is a block the heap allocated with VirtualAlloc (the list entry at its start
                       links into that heap). The process heap is also the C runtime's malloc heap (UCRT uses it).
  executable private   private executable memory: HashLink JIT code and trampolines
  private write-combined  private memory mapped write-combined or uncached: GPU driver allocations (upload heaps,
                       command buffers, staging and dynamic resources the GPU reads from system memory)
  private rw           every other private allocation: HashLink GC pages (--gc-heap-mb, from exosuit.memory, says how
                       much of it the GC holds), GPU driver and D3D allocations, and native code calling VirtualAlloc
For each bucket: committed MB, private commit MB (what counts in the process's private bytes), working set MB (resident)
and its private part. --gpu adds the GPU Process Memory counters (dedicated and shared GPU memory of the process).
Windows only; run it as the same user as the process.
"""
from __future__ import annotations

import argparse
import bisect
import collections
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import subprocess
import sys

MB = 2**20
PAGE = 4096

MEM_COMMIT, MEM_RESERVE, MEM_FREE = 0x1000, 0x2000, 0x10000
MEM_PRIVATE, MEM_MAPPED, MEM_IMAGE = 0x20000, 0x40000, 0x1000000
PAGE_GUARD, PAGE_NOACCESS, PAGE_NOCACHE, PAGE_WRITECOMBINE = 0x100, 0x01, 0x200, 0x400
EXECUTE = 0x10 | 0x20 | 0x40 | 0x80
WRITE_COPY = 0x08 | 0x80

PROCESS_QUERY_INFORMATION, PROCESS_VM_READ = 0x0400, 0x0010
THREAD_QUERY_INFORMATION = 0x0040

HEAP_SEGMENT_SIGNATURE = 0xFFEEFFEE
SEGMENT_HEAP_SIGNATURE = 0xDDEEDDEE


class MEMORY_BASIC_INFORMATION(ctypes.Structure):
    _fields_ = [("BaseAddress", ctypes.c_uint64), ("AllocationBase", ctypes.c_uint64),
                ("AllocationProtect", wintypes.DWORD), ("PartitionId", wintypes.WORD), ("RegionSize", ctypes.c_uint64),
                ("State", wintypes.DWORD), ("Protect", wintypes.DWORD), ("Type", wintypes.DWORD)]


class MODULEINFO(ctypes.Structure):
    _fields_ = [("lpBaseOfDll", ctypes.c_void_p), ("SizeOfImage", wintypes.DWORD), ("EntryPoint", ctypes.c_void_p)]


class PROCESS_BASIC_INFORMATION(ctypes.Structure):
    _fields_ = [("ExitStatus", ctypes.c_void_p), ("PebBaseAddress", ctypes.c_void_p),
                ("AffinityMask", ctypes.c_void_p), ("BasePriority", ctypes.c_void_p),
                ("UniqueProcessId", ctypes.c_void_p), ("InheritedFromUniqueProcessId", ctypes.c_void_p)]


class THREAD_BASIC_INFORMATION(ctypes.Structure):
    _fields_ = [("ExitStatus", ctypes.c_long), ("TebBaseAddress", ctypes.c_void_p),
                ("UniqueProcess", ctypes.c_void_p), ("UniqueThread", ctypes.c_void_p),
                ("AffinityMask", ctypes.c_void_p), ("Priority", ctypes.c_long), ("BasePriority", ctypes.c_long)]


kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
psapi = ctypes.WinDLL("psapi", use_last_error=True)
ntdll = ctypes.WinDLL("ntdll")
kernel32.OpenProcess.restype = wintypes.HANDLE
kernel32.OpenThread.restype = wintypes.HANDLE
kernel32.VirtualQueryEx.argtypes = [wintypes.HANDLE, ctypes.c_void_p, ctypes.POINTER(MEMORY_BASIC_INFORMATION),
                                    ctypes.c_size_t]
kernel32.VirtualQueryEx.restype = ctypes.c_size_t
kernel32.ReadProcessMemory.argtypes = [wintypes.HANDLE, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t,
                                       ctypes.POINTER(ctypes.c_size_t)]
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
psapi.QueryWorkingSet.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD]
psapi.EnumProcessModulesEx.argtypes = [wintypes.HANDLE, ctypes.POINTER(ctypes.c_void_p), wintypes.DWORD,
                                       ctypes.POINTER(wintypes.DWORD), wintypes.DWORD]
psapi.GetModuleFileNameExW.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.LPWSTR, wintypes.DWORD]
psapi.GetModuleInformation.argtypes = [wintypes.HANDLE, ctypes.c_void_p, ctypes.POINTER(MODULEINFO), wintypes.DWORD]
psapi.GetMappedFileNameW.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.LPWSTR, wintypes.DWORD]
ntdll.NtQueryInformationProcess.argtypes = [wintypes.HANDLE, ctypes.c_ulong, ctypes.c_void_p, ctypes.c_ulong,
                                            ctypes.POINTER(ctypes.c_ulong)]
ntdll.NtQueryInformationThread.argtypes = [wintypes.HANDLE, ctypes.c_ulong, ctypes.c_void_p, ctypes.c_ulong,
                                           ctypes.POINTER(ctypes.c_ulong)]
try:
    kernel32.GetThreadDescription.argtypes = [wintypes.HANDLE, ctypes.POINTER(ctypes.c_wchar_p)]
except AttributeError:
    pass


def read(process, address: int, size: int) -> bytes | None:
    buffer = ctypes.create_string_buffer(size)
    done = ctypes.c_size_t()
    if not kernel32.ReadProcessMemory(process, ctypes.c_void_p(address), buffer, size, ctypes.byref(done)):
        return None
    return buffer.raw[:done.value]


def u64(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset:offset + 8], "little")


def u32(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset:offset + 4], "little")


def walk(process) -> list[MEMORY_BASIC_INFORMATION]:
    regions, address = [], 0
    info = MEMORY_BASIC_INFORMATION()
    while address < 0x7FFFFFFF0000:
        if not kernel32.VirtualQueryEx(process, ctypes.c_void_p(address), ctypes.byref(info), ctypes.sizeof(info)):
            break
        copy = MEMORY_BASIC_INFORMATION()
        ctypes.memmove(ctypes.byref(copy), ctypes.byref(info), ctypes.sizeof(info))
        regions.append(copy)
        address = info.BaseAddress + info.RegionSize
    return regions


def working_set(process) -> tuple[list[int], list[bool]]:
    """Resident pages: sorted page addresses and whether each is shared."""
    count = 1 << 16
    while True:
        buffer = (ctypes.c_uint64 * (count + 1))()
        if psapi.QueryWorkingSet(process, buffer, ctypes.sizeof(buffer)):
            break
        if ctypes.get_last_error() != 24:  # ERROR_BAD_LENGTH
            raise ctypes.WinError(ctypes.get_last_error())
        count = max(count * 2, buffer[0] + 4096)
    entries = sorted(buffer[1:1 + buffer[0]])
    return [e & ~0xFFF for e in entries], [bool(e & 0x100) for e in entries]


def modules(process) -> list[tuple[int, int, str]]:
    needed = wintypes.DWORD()
    array = (ctypes.c_void_p * 4096)()
    psapi.EnumProcessModulesEx(process, array, ctypes.sizeof(array), ctypes.byref(needed), 3)
    found = []
    for handle in array[:needed.value // ctypes.sizeof(ctypes.c_void_p)]:
        name = ctypes.create_unicode_buffer(1024)
        psapi.GetModuleFileNameExW(process, handle, name, 1024)
        info = MODULEINFO()
        psapi.GetModuleInformation(process, handle, ctypes.byref(info), ctypes.sizeof(info))
        found.append((info.lpBaseOfDll or 0, info.SizeOfImage, name.value))
    return sorted(found)


def mapped_name(process, address: int) -> str:
    name = ctypes.create_unicode_buffer(1024)
    if psapi.GetMappedFileNameW(process, ctypes.c_void_p(address), name, 1024):
        return name.value
    return ""


def module_at(table: list[tuple[int, int, str]], address: int) -> str | None:
    index = bisect.bisect_right([m[0] for m in table], address) - 1
    if index >= 0 and table[index][0] <= address < table[index][0] + table[index][1]:
        return Path(table[index][2]).name
    return None


def threads(pid: int, process, table) -> list[dict]:
    import psutil
    found = []
    for thread in psutil.Process(pid).threads():
        handle = kernel32.OpenThread(THREAD_QUERY_INFORMATION, False, thread.id)
        if not handle:
            continue
        try:
            basic = THREAD_BASIC_INFORMATION()
            if ntdll.NtQueryInformationThread(handle, 0, ctypes.byref(basic), ctypes.sizeof(basic), None) != 0:
                continue
            start = ctypes.c_void_p()
            ntdll.NtQueryInformationThread(handle, 9, ctypes.byref(start), ctypes.sizeof(start), None)
            description = ""
            text = ctypes.c_wchar_p()
            try:
                if kernel32.GetThreadDescription(handle, ctypes.byref(text)) >= 0 and text.value:
                    description = text.value
                    kernel32.LocalFree(text)
            except AttributeError:
                pass
            teb = read(process, basic.TebBaseAddress, 0x18) if basic.TebBaseAddress else None
            if not teb:
                continue
            found.append({"tid": thread.id, "stack_base": u64(teb, 8), "stack_limit": u64(teb, 16),
                          "start": module_at(table, start.value or 0) or hex(start.value or 0),
                          "name": description})
        finally:
            kernel32.CloseHandle(handle)
    return found


def heaps(process) -> tuple[list[int], int]:
    basic = PROCESS_BASIC_INFORMATION()
    if ntdll.NtQueryInformationProcess(process, 0, ctypes.byref(basic), ctypes.sizeof(basic), None) != 0:
        return [], 0
    peb = read(process, basic.PebBaseAddress, 0x100)
    if not peb:
        return [], 0
    default, count, array = u64(peb, 0x30), u32(peb, 0xE8), u64(peb, 0xF0)
    data = read(process, array, 8 * count) or b""
    return [u64(data, 8 * i) for i in range(len(data) // 8)], default


def gpu_counters(pid: int) -> dict:
    """The GPU Process Memory counters of the process, summed over adapters (MB)."""
    script = (f"$c = Get-Counter -ErrorAction SilentlyContinue -Counter '\\GPU Process Memory(pid_{pid}_*)\\*'; "
              "$c.CounterSamples | ForEach-Object { $_.Path + '|' + $_.CookedValue }")
    try:
        out = subprocess.run(["powershell", "-NoProfile", "-Command", script], capture_output=True, text=True,
                             timeout=60).stdout
    except subprocess.TimeoutExpired:
        return {}
    totals: dict[str, float] = collections.defaultdict(float)
    for line in out.splitlines():
        path, _, value = line.rpartition("|")
        if path:
            totals[path.rsplit("\\", 1)[-1]] += float(value or 0)
    return {name: round(value / MB, 1) for name, value in totals.items()}


def walk_heap_segments(process, allocations: dict, owner: dict) -> dict[str, dict]:
    """Busy and free bytes of each NT heap's segments, by walking their block headers (x64 Windows 10/11 layout:
    _HEAP_SEGMENT.FirstEntry at 0x40, LastValidEntry at 0x48; _HEAP.EncodeFlagMask at 0x7c, Encoding at 0x80; a block
    header's 8 bytes at +8 are XOR-encoded, Size in 16-byte units, Flags bit 0 busy, byte 0xb a checksum of bytes 8-10).
    A low-fragmentation-heap bucket is one busy block here, so its free slots count as busy. Uncommitted ranges are
    skipped; a range whose headers do not check out is counted as `unparsed`."""
    totals: dict[str, dict] = {}
    encodings: dict[int, tuple[int, bytes]] = {}
    for base, label in owner.items():
        if not label.startswith(("heap", "process heap")) or label.endswith("large block"):
            continue
        head = read(process, base, 0x50)
        if not head or u32(head, 0x10) != HEAP_SEGMENT_SIGNATURE:
            continue
        heap = u64(head, 0x28)
        if heap not in encodings:
            data = read(process, heap, 0x90) or b""
            encodings[heap] = (u32(data, 0x7C), data[0x88:0x90]) if len(data) >= 0x90 else (0, bytes(8))
        mask, key = encodings[heap]
        first, last = u64(head, 0x40), u64(head, 0x48)
        bucket = totals.setdefault(label, {"busy": 0, "free": 0, "unparsed": 0, "blocks": 0, "free_blocks": 0})
        # Contiguous committed parts form one span (a block may cross into a part with other protection).
        spans: list[list[MEMORY_BASIC_INFORMATION]] = []
        for part in allocations[base]:
            if part.State != MEM_COMMIT:
                spans.append([])
            elif spans and spans[-1]:
                spans[-1].append(part)
            else:
                spans.append([part])
        for span in (s for s in spans if s):
            low = max(span[0].BaseAddress, first)
            high = min(span[-1].BaseAddress + span[-1].RegionSize, last)
            if high <= low:
                continue
            chunks = []
            for part in span:
                start = max(part.BaseAddress, low)
                end = min(part.BaseAddress + part.RegionSize, high)
                if end > start:
                    chunks.append(read(process, start, end - start) or bytes(end - start))
            data = b"".join(chunks)
            offset = 0
            while offset + 16 <= len(data):
                raw = bytearray(data[offset + 8:offset + 16])
                if mask & 0x100000:
                    raw = bytearray(a ^ b for a, b in zip(raw, key))
                size = int.from_bytes(raw[0:2], "little") * 16
                flags = raw[2]
                if size == 0 or raw[3] != raw[0] ^ raw[1] ^ raw[2] or offset + size > len(data):
                    bucket["unparsed"] += len(data) - offset
                    break
                bucket["blocks"] += 1
                if flags & 1:
                    bucket["busy"] += size
                else:
                    bucket["free"] += size
                    bucket["free_blocks"] += 1
                offset += size
    return totals


def breakdown(pid: int, gpu: bool = False, heap_walk: bool = False) -> dict:
    process = kernel32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, pid)
    if not process:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        table = modules(process)
        regions = walk(process)
        pages, shared = working_set(process)
        stacks = threads(pid, process, table)
        heap_list, default_heap = heaps(process)
    except BaseException:
        kernel32.CloseHandle(process)
        raise
    try:
        # Group the committed private regions by allocation, and read each allocation's first bytes.
        allocations: dict[int, list[MEMORY_BASIC_INFORMATION]] = collections.defaultdict(list)
        for region in regions:
            if region.State != MEM_FREE:
                allocations[region.AllocationBase].append(region)
        stack_owner = {}
        for thread in stacks:
            for base, parts in allocations.items():
                if any(p.BaseAddress <= thread["stack_limit"] < p.BaseAddress + p.RegionSize for p in parts):
                    label = thread["name"] or thread["start"]
                    stack_owner[base] = f"stack {label}"
                    break
        heap_set = set(heap_list)
        heap_name = {h: ("process heap (malloc)" if h == default_heap else f"heap {i} {h:#x}")
                     for i, h in enumerate(heap_list)}
        owner: dict[int, str] = {}
        private_bases = [b for b, parts in allocations.items() if parts[0].Type == MEM_PRIVATE]
        heads = {}
        for base in private_bases:
            if base in stack_owner:
                owner[base] = stack_owner[base]
                continue
            if not any(p.State == MEM_COMMIT for p in allocations[base]):
                continue
            first = next(p for p in allocations[base] if p.State == MEM_COMMIT)
            head = read(process, first.BaseAddress, 0x40)
            if not head:
                continue
            heads[base] = head
            signature = u32(head, 0x10)
            if signature == HEAP_SEGMENT_SIGNATURE:
                heap = u64(head, 0x28)
                owner[base] = heap_name.get(heap, f"heap {heap:#x}")
            elif signature == SEGMENT_HEAP_SIGNATURE or base in heap_set:
                owner[base] = heap_name.get(base, f"heap {base:#x}")
        # VirtualAlloc'd heap blocks start with a LIST_ENTRY chained into their heap's VirtualAllocdBlocks list.
        heap_ranges = []
        for base, label in owner.items():
            if label.startswith(("heap", "process heap")):
                size = sum(p.RegionSize for p in allocations[base])
                heap_ranges.append((base, base + size, label))
        changed = True
        while changed:
            changed = False
            for base, head in heads.items():
                if base in owner:
                    continue
                flink, blink = u64(head, 0), u64(head, 8)
                for link in (flink, blink):
                    for low, high, label in heap_ranges:
                        if low <= link < high:
                            owner[base] = label.split(" large block")[0] + " large block"
                            heap_ranges.append((base, base + 16, owner[base]))
                            changed = True
                            break
                    if base in owner:
                        break
        # Buckets.
        page_index = pages
        buckets: dict[str, dict] = collections.defaultdict(lambda: {"commit": 0, "private_commit": 0, "ws": 0,
                                                                     "ws_private": 0, "reserved": 0, "regions": 0})
        gc_candidates = 0
        detail: list[dict] = []
        for base, parts in allocations.items():
            kind = parts[0].Type
            if kind == MEM_IMAGE:
                label = "image " + (module_at(table, base) or mapped_name(process, base).rsplit("\\", 1)[-1])
            elif kind == MEM_MAPPED:
                name = mapped_name(process, base)
                label = "mapped " + (name.rsplit("\\", 1)[-1] if name else "(no file)")
            elif base in owner:
                label = owner[base]
            elif any(p.State == MEM_COMMIT and p.Protect & EXECUTE for p in parts):
                label = "executable private (JIT)"
            elif any(p.State == MEM_COMMIT and p.Protect & (PAGE_WRITECOMBINE | PAGE_NOCACHE) for p in parts):
                label = "private write-combined (GPU driver)"
            else:
                label = "private rw"
            bucket = buckets[label]
            bucket["regions"] += 1
            all_committed = all(p.State == MEM_COMMIT for p in parts)
            size = sum(p.RegionSize for p in parts)
            if label == "private rw" and all_committed and base % 0x10000 == 0 and size % 0x10000 == 0:
                bucket.setdefault("whole_64k_allocations", 0)
                bucket["whole_64k_allocations"] += size
                gc_candidates += size
            if label.startswith(("private", "executable")) or label.endswith("large block"):
                committed_parts = [p for p in parts if p.State == MEM_COMMIT]
                commit = sum(p.RegionSize for p in committed_parts)
                resident = sum(bisect.bisect_left(page_index, p.BaseAddress + p.RegionSize)
                               - bisect.bisect_left(page_index, p.BaseAddress) for p in committed_parts) * PAGE
                head = heads.get(base, b"")
                detail.append({"base": hex(base), "label": label, "reserved_kb": size // 1024,
                               "commit_kb": commit // 1024, "ws_kb": resident // 1024,
                               "protect": hex(committed_parts[0].Protect) if committed_parts else "",
                               "whole_64k": all_committed and base % 0x10000 == 0 and size % 0x10000 == 0,
                               "head": head[:32].hex()})
            for part in parts:
                bucket["reserved"] += part.RegionSize
                if part.State != MEM_COMMIT:
                    continue
                bucket["commit"] += part.RegionSize
                if kind == MEM_PRIVATE:
                    bucket["private_commit"] += part.RegionSize
                low = bisect.bisect_left(page_index, part.BaseAddress)
                high = bisect.bisect_left(page_index, part.BaseAddress + part.RegionSize)
                resident = high - low
                resident_shared = sum(shared[low:high])
                bucket["ws"] += resident * PAGE
                bucket["ws_private"] += (resident - resident_shared) * PAGE
                if kind == MEM_IMAGE and part.Protect & WRITE_COPY:
                    # A module's copy-on-write pages are charged as private commit when it is mapped...
                    bucket["private_commit"] += part.RegionSize
                elif kind == MEM_IMAGE:
                    # ...and the ones it wrote (now read-write) are private copies.
                    bucket["private_commit"] += (resident - resident_shared) * PAGE
        result = {"pid": pid, "buckets": {}, "threads": len(stacks), "heaps": len(heap_list),
                  "modules": len(table)}
        for label, bucket in buckets.items():
            result["buckets"][label] = {k: round(v / MB, 2) if k != "regions" else v for k, v in bucket.items()}
        totals = collections.Counter()
        for bucket in buckets.values():
            for key in ("commit", "private_commit", "ws", "ws_private", "reserved"):
                totals[key] += bucket[key]
        result["totals"] = {k: round(v / MB, 1) for k, v in totals.items()}
        result["private_rw_whole_64k_mb"] = round(gc_candidates / MB, 1)
        # Private allocations of 64 KB or more outside heaps and stacks, largest commit first (for diffs between runs).
        result["private_allocations"] = sorted((d for d in detail if d["commit_kb"] >= 64), key=lambda d: -d["commit_kb"])
        try:
            import psutil
            info = psutil.Process(pid).memory_info()
            result["psutil"] = {"rss_mb": round(info.wset / MB, 1), "private_mb": round(info.private / MB, 1)}
        except Exception:  # noqa: BLE001
            pass
        if gpu:
            result["gpu"] = gpu_counters(pid)
        if heap_walk:
            result["heap_walk"] = {label: {k: round(v / MB, 1) if k in ("busy", "free", "unparsed") else v
                                           for k, v in t.items()}
                                   for label, t in walk_heap_segments(process, allocations, owner).items()}
        return result
    finally:
        kernel32.CloseHandle(process)


def groups(result: dict) -> dict[str, dict]:
    """Coarse owner groups: images by kind, heaps, stacks, mapped files, JIT, other private."""
    out: dict[str, dict] = collections.defaultdict(lambda: collections.Counter())
    gpu_modules = ("nvwgf2um", "nvldumd", "nvgpucomp", "nvoglv", "nvapi", "igd", "igc", "igdusc", "d3d", "dxgi",
                   "dxcore", "d3dcompiler", "nvd3dum", "nvdxgdmal", "nvspcap", "nvppe")
    for label, bucket in result["buckets"].items():
        name = label.lower()
        if name.startswith("image "):
            module = name[6:]
            if module.startswith(gpu_modules):
                group = "image: GPU driver / D3D"
            elif module.endswith((".hdll",)) or module in ("hl.exe", "libhl.dll", "nativekit.dll", "nativekit_ui.dll",
                                                            "nativekit_gpu.dll", "terminalkit.dll",
                                                            "textmate_regex.dll", "exosuit_plugin_host.dll",
                                                            "exosuit_clipboard.dll", "exosuit_artifact_preview.dll",
                                                            "nativekit_application_icon.dll", "webview2loader.dll"):
                group = "image: HashLink + app native"
            else:
                group = "image: Windows and other DLLs"
        elif name.startswith("mapped "):
            group = "mapped (no file) sections" if "(no file)" in name else "mapped files"
        elif name.startswith("stack "):
            group = "thread stacks"
        elif "large block" in name:
            group = "heap large blocks (VirtualAlloc)"
        elif name.startswith("process heap"):
            group = "process heap (malloc)"
        elif name.startswith("heap"):
            group = "other heaps"
        elif name.startswith("executable"):
            group = "JIT code"
        elif "write-combined" in name:
            group = "GPU driver write-combined memory"
        else:
            group = "private rw (GC pages + driver + other VirtualAlloc)"
        for key in ("commit", "private_commit", "ws", "ws_private"):
            out[group][key] += bucket[key]
    return {k: {kk: round(vv, 1) for kk, vv in v.items()} for k, v in out.items()}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("pid", type=int)
    parser.add_argument("--json", type=Path)
    parser.add_argument("--gc-heap-mb", type=float)
    parser.add_argument("--gpu", action="store_true")
    parser.add_argument("--top", type=int, default=40)
    parser.add_argument("--heap-walk", action="store_true", help="busy and free bytes in each NT heap's segments")
    options = parser.parse_args()
    if os.name != "nt":
        print("Windows only", file=sys.stderr)
        return 2
    result = breakdown(options.pid, options.gpu, options.heap_walk)
    result["groups"] = groups(result)
    if options.gc_heap_mb is not None:
        result["gc_heap_mb"] = options.gc_heap_mb
    if options.json:
        options.json.write_text(json.dumps(result, indent=2))
    print(f"{'owner':60} {'commit':>8} {'private':>8} {'ws':>8} {'ws priv':>8}  (MB)")
    for label, bucket in sorted(result["groups"].items(), key=lambda kv: -kv[1]["private_commit"] - kv[1]["ws"]):
        print(f"{label:60} {bucket['commit']:8.1f} {bucket['private_commit']:8.1f} {bucket['ws']:8.1f} "
              f"{bucket['ws_private']:8.1f}")
    print()
    rows = sorted(result["buckets"].items(), key=lambda kv: -(kv[1]["private_commit"] + kv[1]["ws"]))
    for label, bucket in rows[:options.top]:
        print(f"{label[:60]:60} {bucket['commit']:8.1f} {bucket['private_commit']:8.1f} {bucket['ws']:8.1f} "
              f"{bucket['ws_private']:8.1f}")
    print("totals", result["totals"], "psutil", result.get("psutil"), "gpu", result.get("gpu"),
          "private rw whole 64K allocations", result["private_rw_whole_64k_mb"])
    for label, walked in result.get("heap_walk", {}).items():
        print("heap walk", label, walked)
    return 0


if __name__ == "__main__":
    sys.exit(main())
