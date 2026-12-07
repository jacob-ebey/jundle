import { useSyncExternalStore } from "react";

function subscribe(onChange: () => void) {
  const controller = new AbortController();
  window.navigation?.addEventListener(
    "currententrychange",
    () => {
      onChange();
    },
    { signal: controller.signal },
  );
  return () => controller.abort();
}

function getSnapshot() {
  return window.navigation?.currentEntry;
}

function getServerSnapshot() {
  return null;
}

export function useNavigationHistoryEntry(): NavigationHistoryEntry | null {
  return useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot);
}
