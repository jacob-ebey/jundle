"use server";

export async function greet(state: string | undefined, formData: FormData) {
  const name = formData.get("name");
  const msg = `Hello, ${name}!`;
  console.log(msg);
  return msg;
}
