"use client";

import { ErrorBoundary as ReactErrorBoundary } from "react-error-boundary";

export function ErrorBoundary({
  children,
  fallback,
}: {
  children?: React.ReactNode;
  fallback?: React.ReactNode;
}) {
  return (
    <ReactErrorBoundary fallback={fallback}>{children}</ReactErrorBoundary>
  );
}
