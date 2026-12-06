"use client-entry";
import "client-only";

import { ErrorBoundary } from "#framework/error-boundary.tsx";
import { hydrate } from "#framework/hydrate.tsx";
import { installRouter } from "#framework/router.ts";

import { DocumentErrorBoundary } from "#components/document-error-boundary.tsx";

hydrate({
  layoutElement: <ErrorBoundary fallback={<DocumentErrorBoundary />} />,
}).then(installRouter);
