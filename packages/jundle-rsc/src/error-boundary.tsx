"use client";

import {
  type ErrorBoundaryProps,
  ErrorBoundary as ReactErrorBoundary,
} from "react-error-boundary";

import { useNavigationHistoryEntry } from "./navigation.ts";

export { useErrorBoundary } from "react-error-boundary";

export function ErrorBoundary({
  children,
  fallback,
  resetKeys,
  resetOnNavigation = true,
}: ErrorBoundaryProps & {
  resetOnNavigation?: boolean;
}) {
  const entry = useNavigationHistoryEntry();
  console.log(entry);
  const keys = resetOnNavigation ? [entry, ...(resetKeys ?? [])] : resetKeys;

  return (
    <ReactErrorBoundary fallback={fallback} resetKeys={keys}>
      {children}
    </ReactErrorBoundary>
  );
}
