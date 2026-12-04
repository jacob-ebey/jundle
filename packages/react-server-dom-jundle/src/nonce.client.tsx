"use client";

import { NonceContext } from "./nonce-client.tsx";

export function NonceProvider({ children, value }: { children?: React.ReactNode; value?: string }) {
  return <NonceContext.Provider value={value}>{children}</NonceContext.Provider>;
}
