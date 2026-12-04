import { cache } from "react";

import { NonceProvider as ClientNonceProvider } from "./nonce.client.tsx";

export type NonceRef = {
  nonce?: string;
};

export const getNonceRef = cache((): NonceRef => ({}));

export function NonceProvider({ children, nonce }: { children?: React.ReactNode; nonce?: string }) {
  const ref = getNonceRef();
  ref.nonce = nonce;
  return <ClientNonceProvider value={nonce}>{children}</ClientNonceProvider>;
}
