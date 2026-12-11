"use server";

import { redirect } from "@jundle/rsc/actions";
import { parseCounterForm } from "./counter.shared.ts";

const delay = 300;

export async function countReducer(count: number, formData: FormData) {
  const parsed = parseCounterForm(formData);
  const newCount = parsed.intent === "decrement" ? count - 1 : count + 1;
  console.log(`${parsed.intent} from ${count} to ${newCount} with ${delay}md delay`);
  await new Promise((r) => setTimeout(r, delay));
  if (newCount > 6) throw new Error("oops");
  if (newCount < -6) redirect("/");
  return newCount;
}
