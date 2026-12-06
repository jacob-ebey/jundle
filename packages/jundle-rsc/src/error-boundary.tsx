"use client";

import { useEffect } from "hono/jsx";
import {
  type ErrorBoundaryProps,
  ErrorBoundary as ReactErrorBoundary,
  useErrorBoundary,
} from "react-error-boundary";

export { useErrorBoundary } from "react-error-boundary";

export function ErrorBoundary({
  children,
  fallback,
  resetOnNavigation = true,
}: ErrorBoundaryProps & {
  resetOnNavigation?: boolean;
}) {
  return (
    <ReactErrorBoundary fallback={fallback}>
      {resetOnNavigation ? <ResetOnNavigation /> : null}
      {children}
    </ReactErrorBoundary>
  );
}

export function ResetOnNavigation() {
  const { resetBoundary } = useErrorBoundary();
  // useEffect(() => {
  //   console.log("HERE", window.navigation);
  //   const controller = new AbortController();
  //   window.navigation?.addEventListener(
  //     "navigate",
  //     () => {
  //       console.log("RESET!");
  //     },
  //     { signal: controller.signal },
  //   );
  //   return () => controller.abort();
  // }, [resetBoundary]);
  return null;
}
