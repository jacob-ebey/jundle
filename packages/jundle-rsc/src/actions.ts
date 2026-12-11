import { AsyncLocalStorage } from "node:async_hooks";
import type { ReactFormState } from "react-dom/client";
import {
  createTemporaryReferenceSet,
  decodeAction,
  decodeFormState,
  decodeReply,
  loadServerFunction,
} from "react-server-dom-jundle/server";

type Enumerate<N extends number, A extends number[] = []> = A["length"] extends N
  ? A[number]
  : Enumerate<N, [...A, A["length"]]>;

type Range<From extends number, To extends number> = Exclude<Enumerate<To>, Enumerate<From>>;

type ActionsContext = {
  redirect?: ActionRedirect;
};

export type ActionRedirect = { location: string; status: number };

const ActionsStore = new AsyncLocalStorage<ActionsContext>();

export function redirect(location: string, status: Range<300, 400> = 302) {
  const ctx = ActionsStore.getStore();
  if (!ctx) {
    throw new Error("redirect() can only be called in server actions");
  }
  ctx.redirect = {
    location,
    status,
  };
}

export type CallActionResult = {
  action?: Promise<unknown>;
  formState?: ReactFormState;
  temporaryReferences?: unknown;
  redirect?: ActionRedirect;
};

export async function callAction(request: Request): Promise<CallActionResult | undefined> {
  if (request.method !== "POST") return;

  const actionId = request.headers.get("X-Action-Id");
  const contentType = request.headers.get("Content-Type");
  const isFormData = contentType && contentType.match(/\bmultipart\/form-data\b/);
  if (actionId) {
    try {
      const bodyPromise =
        isFormData || contentType?.match(/\bapplication\/x-www-form-urlencoded\b/)
          ? request.formData()
          : request.text();

      const temporaryReferences = createTemporaryReferenceSet();
      const [func, args] = await Promise.all([
        loadServerFunction(actionId),
        bodyPromise.then((body) => decodeReply(body, { temporaryReferences })),
      ]);
      const ctx: ActionsContext = {};
      const action = ActionsStore.run(ctx, () => Promise.resolve(func(...args)));
      await action.catch(() => {});
      return { action, temporaryReferences, redirect: ctx.redirect };
    } catch (reason) {
      return { action: Promise.reject(reason) };
    }
  } else if (isFormData) {
    const body = await request.formData();
    const action = await decodeAction(body);
    try {
      const ctx: ActionsContext = {};
      const result = ActionsStore.run(ctx, async () => await action());
      const formState = await decodeFormState(result, body);
      return { formState, redirect: ctx.redirect };
    } catch {}
  }
}
