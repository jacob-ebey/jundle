import { createContext, use } from "react";

export const NonceContext = createContext<string | undefined>(undefined);

export function useNonce() {
  return use(NonceContext);
}
