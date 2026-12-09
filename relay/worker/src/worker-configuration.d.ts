import type { MachineRelay } from "./index";

declare global {
  interface Env {
    MACHINE_RELAY: DurableObjectNamespace<MachineRelay>;
    ALLOWED_ORIGINS?: string;
    RELAY_ADMIN_TOKEN?: string;
  }

  namespace Cloudflare {
    interface Env {
      MACHINE_RELAY: DurableObjectNamespace<MachineRelay>;
      ALLOWED_ORIGINS?: string;
      RELAY_ADMIN_TOKEN?: string;
    }
  }
}

export {};
