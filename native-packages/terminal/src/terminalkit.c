#include "terminalkit_cells.h"
#include "terminal_emulator.h"
#include <limits.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TERMINALKIT_REPLY_LIMIT (1024u * 1024u)

struct terminalkit_handle {
    terminal_emulator_t *emulator;
    int columns, rows, has_peek_row, snapshot_valid, snapshot_failed, dirty;
    terminalkit_cell *cells;
    uint64_t *row_ids;
    uint64_t *row_hashes;
    uint8_t *changed;
    uint8_t *text;
    size_t text_size, text_capacity;
    terminalkit_output_callback output_callback;
    void *output_user_data;
    uint8_t *replies;
    uint32_t reply_size, reply_capacity;
    int reply_overflow;
};

static void emit_reply(const char *bytes, int length, void *user_data) {
    terminalkit_handle *kit = user_data;
    if (!kit || !bytes || length <= 0) return;
    if (kit->output_callback) {
        kit->output_callback(bytes, length, kit->output_user_data);
        return;
    }
    if ((uint32_t)length > TERMINALKIT_REPLY_LIMIT - kit->reply_size) {
        kit->reply_overflow = 1;
        return;
    }
    uint32_t needed = kit->reply_size + (uint32_t)length;
    if (needed > kit->reply_capacity) {
        uint32_t capacity = kit->reply_capacity ? kit->reply_capacity : 256;
        while (capacity < needed)
            capacity = capacity > TERMINALKIT_REPLY_LIMIT / 2
                ? TERMINALKIT_REPLY_LIMIT : capacity * 2;
        uint8_t *grown = realloc(kit->replies, capacity);
        if (!grown) { kit->reply_overflow = 1; return; }
        kit->replies = grown; kit->reply_capacity = capacity;
    }
    memcpy(kit->replies + kit->reply_size, bytes, (size_t)length);
    kit->reply_size = needed;
}

static int allocate_grid(terminalkit_handle *kit, int columns, int rows) {
    if (columns < 1 || rows < 1 || rows >= INT_MAX)
        return 0;
    size_t row_slots = (size_t)rows + 1;
    if ((size_t)columns > SIZE_MAX / row_slots ||
        (size_t)columns * row_slots > SIZE_MAX / sizeof(terminalkit_cell))
        return 0;
    terminalkit_cell *cells = calloc((size_t)columns * row_slots, sizeof(*cells));
    uint64_t *ids = calloc(row_slots, sizeof(*ids));
    uint64_t *hashes = calloc(row_slots, sizeof(*hashes));
    uint8_t *changed = calloc(row_slots, 1);
    if (!cells || !ids || !hashes || !changed) {
        free(cells); free(ids); free(hashes); free(changed);
        return 0;
    }
    free(kit->cells); free(kit->row_ids); free(kit->row_hashes); free(kit->changed);
    kit->cells = cells; kit->row_ids = ids; kit->row_hashes = hashes; kit->changed = changed;
    kit->columns = columns; kit->rows = rows; kit->has_peek_row = 0; kit->snapshot_valid = 0; kit->dirty = 1;
    return 1;
}

int terminalkit_open(int columns, int rows, int scrollback_limit,
    const char *term, terminalkit_handle **out_kit) {
    if (!out_kit || columns < 1 || rows < 1 || scrollback_limit < 0) return 0;
    *out_kit = NULL;
    terminalkit_handle *kit = calloc(1, sizeof(*kit));
    if (!kit) return 0;
    if (!allocate_grid(kit, columns, rows)) { free(kit); return 0; }
    kit->emulator = terminal_emulator_new(columns, rows, scrollback_limit,
        term ? term : "xterm-256color");
    if (!kit->emulator) { terminalkit_close(kit); return 0; }
    terminal_emulator_set_input_callback(kit->emulator, emit_reply, kit);
    *out_kit = kit;
    return 1;
}

void terminalkit_close(terminalkit_handle *kit) {
    if (!kit) return;
    terminal_emulator_free(kit->emulator);
    free(kit->cells); free(kit->row_ids); free(kit->row_hashes);
    free(kit->changed); free(kit->text); free(kit->replies);
    free(kit);
}
int terminalkit_feed(terminalkit_handle *kit, const uint8_t *bytes, uint64_t size) {
    if (!kit || (!bytes && size) || size > SIZE_MAX) return -1;
    if (size) kit->dirty = 1;
    return terminal_emulator_feed(kit->emulator, (const char *)bytes, (size_t)size);
}
int terminalkit_feed_range(terminalkit_handle *kit, const uint8_t *bytes,
    uint64_t buffer_size, uint64_t offset, uint64_t size) {
    if (!kit || (!bytes && buffer_size) || offset > buffer_size ||
        size > buffer_size - offset || offset > SIZE_MAX || size > SIZE_MAX)
        return -1;
    return terminalkit_feed(kit, bytes ? bytes + (size_t)offset : NULL, size);
}
void terminalkit_resize(terminalkit_handle *kit, int columns, int rows) {
    if (!kit || columns < 1 || rows < 1 || !allocate_grid(kit, columns, rows)) return;
    terminal_emulator_resize(kit->emulator, columns, rows);
}
int terminalkit_columns(terminalkit_handle *kit) { return kit ? kit->columns : 0; }
int terminalkit_rows(terminalkit_handle *kit) { return kit ? kit->rows : 0; }
int terminalkit_cursor(terminalkit_handle *kit, int *column, int *row, int *mode) {
    return kit && terminal_emulator_cursor(kit->emulator, column, row, mode);
}
int terminalkit_mouse_mode(terminalkit_handle *kit) {
    int mode = 0;
    if (kit) terminal_emulator_modes(kit->emulator, NULL, NULL, &mode, NULL, NULL, NULL);
    return mode;
}
int terminalkit_focus_reporting(terminalkit_handle *kit) {
    int mode = 0;
    if (kit) terminal_emulator_modes(kit->emulator, NULL, NULL, NULL, NULL, NULL, &mode);
    return mode;
}
int terminalkit_synchronized_output_generation(terminalkit_handle *kit) {
    return kit ? terminal_emulator_synchronized_output_generation(kit->emulator) : 0;
}

int terminalkit_synchronized_output(terminalkit_handle *kit) {
    return kit && terminal_emulator_synchronized_output(kit->emulator);
}
int terminalkit_alternate_screen(terminalkit_handle *kit) {
    return kit && terminal_emulator_alternate_screen(kit->emulator);
}
int terminalkit_win32_input_mode(terminalkit_handle *kit) {
    return kit && terminal_emulator_win32_input_mode(kit->emulator);
}
int terminalkit_keyboard_flags(terminalkit_handle *kit) {
    return kit ? terminal_emulator_keyboard_flags(kit->emulator) : 0;
}
const char *terminalkit_title(terminalkit_handle *kit) {
    return kit ? terminal_emulator_name(kit->emulator) : NULL;
}
void terminalkit_focus(terminalkit_handle *kit, int focused) {
    if (kit) terminal_emulator_focus(kit->emulator, focused);
}
void terminalkit_set_default_colors(terminalkit_handle *kit, uint32_t foreground, uint32_t background) {
    if (kit) terminal_emulator_set_default_colors(kit->emulator, foreground, background);
}
void terminalkit_set_output_callback(terminalkit_handle *kit,
    terminalkit_output_callback callback, void *user_data) {
    if (!kit) return;
    kit->output_callback = callback;
    kit->output_user_data = user_data;
}
/* Length of the well-formed UTF-8 sequence at bytes[0], or 0. */
static size_t utf8_sequence(const uint8_t *bytes, size_t size, uint32_t *codepoint) {
    uint8_t lead = bytes[0];
    size_t length = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 0;
    if (!length || lead > 0xf4 || length > size) return 0;
    uint32_t value = lead & (0x7fu >> length);
    for (size_t i = 1; i < length; ++i) {
        if ((bytes[i] & 0xc0) != 0x80) return 0;
        value = value << 6 | (bytes[i] & 0x3fu);
    }
    static const uint32_t minimum[] = {0, 0, 0x80, 0x800, 0x10000};
    if (value < minimum[length] || value > 0x10ffff || (value >= 0xd800 && value < 0xe000))
        return 0;
    *codepoint = value;
    return length;
}

/* A key press and release carrying one UTF-16 unit: CSI Vk;Sc;Uc;Kd;Cs;Rc _ */
static int win32_key(char *out, uint32_t unit) {
    char down[24], up[24];
    int a = snprintf(down, sizeof(down), "\033[0;0;%u;1;0;1_", (unsigned)unit);
    int b = snprintf(up, sizeof(up), "\033[0;0;%u;0;0;1_", (unsigned)unit);
    if (out) { memcpy(out, down, (size_t)a); memcpy(out + a, up, (size_t)b); }
    return a + b;
}

/* Encodes text for the PTY into out (or only measures it when out is NULL). In
 * win32-input-mode non-ASCII characters become key events; ASCII, control bytes
 * and malformed UTF-8 pass through unchanged, as they do outside the mode. */
static uint64_t encode_text(const uint8_t *bytes, uint64_t size, int win32, char *out) {
    if (!win32) {
        if (out) memcpy(out, bytes, (size_t)size);
        return size;
    }
    uint64_t written = 0;
    for (uint64_t i = 0; i < size;) {
        uint32_t codepoint = 0;
        size_t length = bytes[i] < 0x80 ? 0 : utf8_sequence(bytes + i, (size_t)(size - i), &codepoint);
        if (!length) {
            if (out) out[written] = (char)bytes[i];
            written++;
            i++;
            continue;
        }
        if (codepoint >= 0x10000) {
            written += win32_key(out ? out + written : NULL, 0xd800 + ((codepoint - 0x10000) >> 10));
            written += win32_key(out ? out + written : NULL, 0xdc00 + ((codepoint - 0x10000) & 0x3ff));
        } else written += win32_key(out ? out + written : NULL, codepoint);
        i += length;
    }
    return written;
}

static int emit_text(terminalkit_handle *kit, const uint8_t *bytes, uint64_t size, int bracketed) {
    if (!kit || (!bytes && size) || size > TERMINALKIT_REPLY_LIMIT) return -1;
    if (!size) return 0;
    int win32 = terminal_emulator_win32_input_mode(kit->emulator);
    uint64_t encoded = encode_text(bytes, size, win32, NULL);
    uint64_t needed = encoded + (bracketed ? 12u : 0u);
    if (needed > TERMINALKIT_REPLY_LIMIT) return -1;
    if (!kit->output_callback) {
        if (kit->reply_overflow || needed > TERMINALKIT_REPLY_LIMIT - kit->reply_size)
            return -1;
        needed += kit->reply_size;
        if (needed > kit->reply_capacity) {
            uint8_t *grown = realloc(kit->replies, (size_t)needed);
            if (!grown) return -1;
            kit->replies = grown;
            kit->reply_capacity = (uint32_t)needed;
        }
    }
    char *text = (char *)bytes;
    if (win32 && !(text = malloc((size_t)encoded))) return -1;
    if (win32) encode_text(bytes, size, 1, text);
    if (bracketed) emit_reply("\033[200~", 6, kit);
    emit_reply(text, (int)encoded, kit);
    if (bracketed) emit_reply("\033[201~", 6, kit);
    if (win32) free(text);
    return 0;
}

int terminalkit_paste(terminalkit_handle *kit, const uint8_t *bytes, uint64_t size) {
    int mode = 0;
    if (kit) terminal_emulator_modes(kit->emulator, NULL, NULL, NULL, NULL, &mode, NULL);
    return emit_text(kit, bytes, size, mode);
}
int terminalkit_input_text(terminalkit_handle *kit, const uint8_t *bytes, uint64_t size) {
    return emit_text(kit, bytes, size, 0);
}
int terminalkit_keyboard(terminalkit_handle *kit, const char *key_name,
    uint32_t modifiers, uint32_t unicode) {
    return kit && terminal_emulator_keyboard(kit->emulator, key_name, modifiers, unicode);
}
int terminalkit_mouse(terminalkit_handle *kit, uint32_t x, uint32_t y,
    uint32_t button, uint32_t event, uint8_t modifiers) {
    return kit && terminal_emulator_mouse(kit->emulator, x, y, button, event, modifiers);
}
int terminalkit_selection(terminalkit_handle *kit, uint32_t column, uint32_t row, int operation) {
    if (!kit) return -1;
    int status = terminal_emulator_selection(kit->emulator, column, row, operation);
    if (!status) kit->dirty = 1;
    return status;
}
int terminalkit_selection_copy(terminalkit_handle *kit, uint8_t *buffer, uint32_t *inout_size) {
    if (!kit || !inout_size) return -1;
    size_t written = 0;
    int status = terminal_emulator_selection_copy(kit->emulator, (char *)buffer, *inout_size, &written);
    if (written > UINT32_MAX) return -1;
    *inout_size = (uint32_t)written;
    if (status == -ENOENT) return -2;
    return status < 0 ? -1 : status;
}
void terminalkit_scrollback(terminalkit_handle *kit, int position, int *current, int *total) {
    if (!kit) return;
    int before = 0;
    terminal_emulator_scrollback(kit->emulator, -1, &before, NULL);
    terminal_emulator_scrollback(kit->emulator, position, current, total);
    if (position >= 0 && current && *current != before) kit->dirty = 1;
}

/* What the owner keeps above the screen (TerminalHostProtocol.SCROLLBACK_ROWS), and a byte bound for its rendering. */
#define TERMINALKIT_HISTORY_ROWS 10000
#define TERMINALKIT_HISTORY_LIMIT (16u * 1024u * 1024u)
typedef struct history_export {
    uint32_t *sizes;
    int origin, first, previous;
    uint8_t *buffer;
    size_t written;
} history_export;

static int history_color(char *out, uint32_t color, int foreground) {
    unsigned mode = color & 3u;
    if (mode == 2)
        return sprintf(out, ";%d;5;%u", foreground ? 38 : 48, (color >> 8) & 255u);
    if (mode == 3)
        return sprintf(out, ";%d;2;%u;%u;%u", foreground ? 38 : 48,
            (color >> 8) & 255u, (color >> 16) & 255u, color >> 24);
    return 0;
}

static void history_line(int row, int column, int cells, uint64_t style,
    const char *text, int length, int overflow, void *data) {
    (void)column; (void)cells; (void)overflow;
    history_export *out = data;
    if (row < out->first || length < 0) return;
    uint32_t fg = (uint32_t)style, bg = (uint32_t)(style >> 32);
    int inverse = (fg & 3u) == 1 || (bg & 3u) == 1;
    char sgr[128];
    int n = sprintf(sgr, "\033[0%s%s%s%s", (fg & 8) ? ";1" : "",
        (fg & 16) ? ";3" : "", (fg & 32) ? ";4" : "", inverse ? ";7" : "");
    if (inverse) {
        uint32_t swap = fg; fg = bg; bg = swap;
        if ((fg & 3u) == 1) fg &= ~3u;
        if ((bg & 3u) == 1) bg &= ~3u;
    }
    n += history_color(sgr + n, fg, 1);
    n += history_color(sgr + n, bg, 0);
    sgr[n++] = 'm';
    if (out->sizes) {
        out->sizes[row - out->origin] += (uint32_t)n + (uint32_t)length;
        return;
    }
    if (row != out->previous && out->previous != INT_MIN) {
        memcpy(out->buffer + out->written, "\r\n", 2); out->written += 2;
    }
    out->previous = row;
    memcpy(out->buffer + out->written, sgr, (size_t)n); out->written += (size_t)n;
    memcpy(out->buffer + out->written, text, (size_t)length); out->written += (size_t)length;
}

int terminalkit_history_copy(terminalkit_handle *kit, uint8_t *buffer, uint32_t *inout_size) {
    if (!kit || !inout_size) return -1;
    int current = 0, total = 0, x = 0, y = 0, mode = 0;
    terminal_emulator_scrollback(kit->emulator, -1, &current, &total);
    /* The owner keeps at most TERMINALKIT_HISTORY_ROWS rows; bound standalone callers too. */
    if (total > TERMINALKIT_HISTORY_ROWS) total = TERMINALKIT_HISTORY_ROWS;
    if (kit->columns > 512 || kit->rows > 256) return -1;
    size_t count = (size_t)total + (size_t)kit->rows;
    uint32_t *sizes = calloc(count, sizeof(*sizes));
    if (!sizes) return -1;
    history_export out = {.sizes = sizes, .origin = -total, .first = -total};
    terminal_emulator_for_each_history_line(kit->emulator, -total, kit->rows - 1, history_line, &out);
    size_t body = 0, first = 0;
    for (size_t i = 0; i < count; ++i) body += sizes[i] + 2;
    /* Every retained row starts with a complete SGR reset. Never cut UTF-8 or VT. */
    while (first + 1 < count && body > TERMINALKIT_HISTORY_LIMIT - 128) body -= sizes[first++] + 2;
    free(sizes);
    if (body > TERMINALKIT_HISTORY_LIMIT - 128) return -1;
    if (body >= 2) body -= 2;
    static const char prefix[] = "\033[3J\033c\033[?7l";
    char suffix[64];
    terminal_emulator_cursor(kit->emulator, &x, &y, &mode);
    int n = snprintf(suffix, sizeof(suffix), "\033[0m\033[?7h\033[%d;%dH", y + 1, x + 1);
    size_t needed = sizeof(prefix) - 1 + body + (size_t)n;
    uint32_t capacity = *inout_size;
    *inout_size = (uint32_t)needed;
    if (!buffer || capacity < needed) return 1;
    memcpy(buffer, prefix, sizeof(prefix) - 1);
    out.sizes = NULL; out.first = (int)first - total; out.previous = INT_MIN;
    out.buffer = buffer; out.written = sizeof(prefix) - 1;
    terminal_emulator_for_each_history_line(kit->emulator, out.first, kit->rows - 1, history_line, &out);
    memcpy(buffer + out.written, suffix, (size_t)n);
    return out.written + (size_t)n == needed ? 0 : -1;
}

void terminalkit_disable_checkpoints(terminalkit_handle *kit) {
    if (kit) terminal_emulator_disable_checkpoints(kit->emulator);
}
uint64_t terminalkit_checkpoint_size(terminalkit_handle *kit) {
    return kit ? (uint64_t)terminal_emulator_checkpoint_size(kit->emulator) : 0;
}
int terminalkit_checkpoint(terminalkit_handle *kit, void *buffer,
    uint64_t capacity, uint64_t *written) {
    size_t size = 0;
    if (!kit || capacity > SIZE_MAX || !written) return 0;
    int ok = terminal_emulator_checkpoint(kit->emulator, buffer, (size_t)capacity, &size);
    *written = (uint64_t)size;
    return ok;
}
int terminalkit_restore(terminalkit_handle *kit, const void *data, uint64_t size) {
    if (!kit || !data || size > SIZE_MAX ||
        !terminal_emulator_restore_checkpoint(kit->emulator, data, (size_t)size)) return 0;
    int columns = 0, rows = 0;
    terminal_emulator_dimensions(kit->emulator, &columns, &rows);
    return allocate_grid(kit, columns, rows);
}
int terminalkit_restore_screen_snapshot(terminalkit_handle *kit,
    const void *data, uint64_t size) {
    if (!kit || !data || size > SIZE_MAX ||
        !terminal_emulator_restore_screen_snapshot(kit->emulator, data, (size_t)size))
        return 0;
    /* A viewport replacement cannot be represented by the historical VT
     * replay log, so never expose a misleading checkpoint afterwards. */
    terminal_emulator_disable_checkpoints(kit->emulator);
    int columns = 0, rows = 0;
    terminal_emulator_dimensions(kit->emulator, &columns, &rows);
    return allocate_grid(kit, columns, rows);
}
void terminalkit_modes(terminalkit_handle *kit, int *cursor_keys, int *keypad,
    int *mouse_tracking, int *mouse_encoding, int *paste, int *focus) {
    if (kit) terminal_emulator_modes(kit->emulator, cursor_keys, keypad,
        mouse_tracking, mouse_encoding, paste, focus);
}

static void collect_cell(int row, int column, int width, uint64_t style,
    const char *text, int length, void *user_data) {
    terminalkit_handle *kit = user_data;
    if (row < 0 || row >= kit->rows + kit->has_peek_row || column < 0 || column >= kit->columns || length < 0)
        return;
    if ((size_t)length > SIZE_MAX - kit->text_size) { kit->snapshot_failed = 1; return; }
    size_t needed = kit->text_size + (size_t)length;
    if (needed > UINT32_MAX) { kit->snapshot_failed = 1; return; }
    if (needed > kit->text_capacity) {
        size_t capacity = kit->text_capacity ? kit->text_capacity : 1024;
        while (capacity < needed) capacity = capacity > SIZE_MAX / 2 ? needed : capacity * 2;
        uint8_t *grown = realloc(kit->text, capacity);
        if (!grown) { kit->snapshot_failed = 1; return; }
        kit->text = grown; kit->text_capacity = capacity;
    }
    terminalkit_cell *cell = &kit->cells[(size_t)row * kit->columns + column];
    cell->text_offset = (uint32_t)kit->text_size;
    cell->text_length = (uint32_t)length;
    cell->width = (uint32_t)width;
    cell->style = style;
    if (length) memcpy(kit->text + kit->text_size, text, (size_t)length);
    kit->text_size = needed;
}

static uint64_t hash_bytes(uint64_t hash, const void *data, size_t size) {
    const uint8_t *bytes = data;
    for (size_t i = 0; i < size; ++i) {
        hash ^= bytes[i];
        hash *= UINT64_C(1099511628211);
    }
    return hash;
}

int terminalkit_snapshot(terminalkit_handle *kit) {
    if (!kit) return -1;
    if (kit->snapshot_valid && !kit->dirty) {
        memset(kit->changed, 0, (size_t)(kit->rows + 1));
        return 0;
    }
    int sb_current = 0;
    terminal_emulator_scrollback(kit->emulator, -1, &sb_current, NULL);
    int had_peek = kit->has_peek_row;
    int next_peek = sb_current > 0 ? 1 : 0;
    kit->has_peek_row = next_peek;
    int total_rows = kit->rows + next_peek;
    kit->text_size = 0; kit->snapshot_failed = 0;
    memset(kit->cells, 0, (size_t)kit->columns * (size_t)total_rows * sizeof(*kit->cells));
    if (!terminal_emulator_for_each_cell(kit->emulator, collect_cell, kit) || kit->snapshot_failed) {
        kit->has_peek_row = 0;
        kit->snapshot_valid = 0;
        return -1;
    }
    int count = 0;
    for (int row = 0; row < total_rows; ++row) {
        uint64_t hash = UINT64_C(14695981039346656037);
        for (int col = 0; col < kit->columns; ++col) {
            const terminalkit_cell *cell = &kit->cells[(size_t)row * kit->columns + col];
            hash = hash_bytes(hash, &cell->width, sizeof(cell->width));
            hash = hash_bytes(hash, &cell->style, sizeof(cell->style));
            hash = hash_bytes(hash, &cell->text_length, sizeof(cell->text_length));
            if (cell->text_length)
                hash = hash_bytes(hash, kit->text + cell->text_offset, cell->text_length);
        }
        int row_was_valid = kit->snapshot_valid && (row < kit->rows || had_peek);
        kit->changed[row] = !row_was_valid || kit->row_hashes[row] != hash;
        if (row < kit->rows && kit->changed[row]) ++count;
        kit->row_hashes[row] = hash;
        kit->row_ids[row] = terminal_emulator_row_id(kit->emulator, row);
    }
    if (!next_peek) {
        kit->changed[kit->rows] = 0;
        kit->row_hashes[kit->rows] = 0;
        kit->row_ids[kit->rows] = 0;
    }
    kit->snapshot_valid = 1;
    kit->dirty = 0;
    return count == 0 && (had_peek != next_peek || (next_peek && kit->changed[kit->rows])) ? 1 : count;
}
int terminalkit_row_changed(terminalkit_handle *kit, int row) {
    return kit && row >= 0 && row < kit->rows + kit->has_peek_row && kit->changed[row];
}
uint64_t terminalkit_row_id(terminalkit_handle *kit, int row) {
    return kit && row >= 0 && row < kit->rows + kit->has_peek_row ? kit->row_ids[row] : 0;
}
uint64_t terminalkit_row_hash(terminalkit_handle *kit, int row) {
    return kit && kit->snapshot_valid && row >= 0 && row < kit->rows + kit->has_peek_row ? kit->row_hashes[row] : 0;
}
const terminalkit_cell *terminalkit_cells(terminalkit_handle *kit) { return kit ? kit->cells : NULL; }
const uint8_t *terminalkit_text(terminalkit_handle *kit) { return kit ? kit->text : NULL; }
uint64_t terminalkit_text_size(terminalkit_handle *kit) { return kit ? kit->text_size : 0; }
int terminalkit_row_text_copy(terminalkit_handle *kit, int row,
    uint8_t *buffer, uint32_t *inout_size) {
    if (!kit || !inout_size || row < 0 || row >= kit->rows + kit->has_peek_row || !kit->snapshot_valid)
        return -1;
    uint64_t needed = 0;
    for (int col = 0; col < kit->columns; ++col) {
        const terminalkit_cell *cell = &kit->cells[(size_t)row * kit->columns + col];
        if (!cell->width) continue;
        needed += cell->text_length ? cell->text_length : 1;
    }
    if (needed > UINT32_MAX) return -1;
    uint32_t available = *inout_size;
    *inout_size = (uint32_t)needed;
    if (!buffer || available < needed) return 1;
    uint32_t offset = 0;
    for (int col = 0; col < kit->columns; ++col) {
        const terminalkit_cell *cell = &kit->cells[(size_t)row * kit->columns + col];
        if (!cell->width) continue;
        if (cell->text_length) {
            memcpy(buffer + offset, kit->text + cell->text_offset, cell->text_length);
            offset += cell->text_length;
        } else buffer[offset++] = ' ';
    }
    return 0;
}

static void write_u32(uint8_t *buffer, uint32_t value) {
    for (int i = 0; i < 4; ++i) buffer[i] = (uint8_t)(value >> (8 * i));
}
static void write_u64(uint8_t *buffer, uint64_t value) {
    for (int i = 0; i < 8; ++i) buffer[i] = (uint8_t)(value >> (8 * i));
}
int terminalkit_row_cells_copy(terminalkit_handle *kit, int row,
    uint8_t *buffer, uint32_t *inout_size) {
    if (!kit || !inout_size || row < 0 || row >= kit->rows + kit->has_peek_row || !kit->snapshot_valid)
        return -1;
    uint64_t needed = (uint64_t)kit->columns * 16;
    for (int col = 0; col < kit->columns; ++col)
        needed += kit->cells[(size_t)row * kit->columns + col].text_length;
    if (needed > UINT32_MAX) return -1;
    uint32_t available = *inout_size;
    *inout_size = (uint32_t)needed;
    if (!buffer || available < needed) return 1;
    uint32_t offset = 0;
    for (int col = 0; col < kit->columns; ++col) {
        const terminalkit_cell *cell = &kit->cells[(size_t)row * kit->columns + col];
        write_u64(buffer + offset, cell->style);
        write_u32(buffer + offset + 8, cell->width);
        write_u32(buffer + offset + 12, cell->text_length);
        offset += 16;
        if (cell->text_length) {
            memcpy(buffer + offset, kit->text + cell->text_offset, cell->text_length);
            offset += cell->text_length;
        }
    }
    return 0;
}
int terminalkit_take_replies(terminalkit_handle *kit,
    uint8_t *buffer, uint32_t *inout_size) {
    if (!kit || !inout_size) return -1;
    if (kit->reply_overflow) {
        kit->reply_overflow = 0;
        kit->reply_size = 0;
        *inout_size = 0;
        return -2;
    }
    uint32_t available = *inout_size;
    *inout_size = kit->reply_size;
    if (kit->reply_size == 0) return 0;
    if (!buffer || available < kit->reply_size) return 1;
    memcpy(buffer, kit->replies, kit->reply_size);
    kit->reply_size = 0;
    return 0;
}
