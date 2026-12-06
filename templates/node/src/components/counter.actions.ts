"use server";

import { parseCounterForm } from "./counter.shared.ts";

const delay = 300;

export async function countReducer(count: number, formData: FormData) {
  const parsed = parseCounterForm(formData);
  const newCount = parsed.intent === "decrement" ? count - 1 : count + 1;
  console.log(
    `${parsed.intent} from ${count} to ${newCount} with ${delay}md delay`,
  );
  await new Promise((r) => setTimeout(r, delay));
  if (count === 6) throw new Error("no count greater than 6");
  return newCount;
}
