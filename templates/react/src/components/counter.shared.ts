import * as s from "remix/data-schema";
import * as f from "remix/data-schema/form-data";

const Schema = s.union([
  f.object({
    intent: f.field(s.literal("decrement")),
  }),
  f.object({
    intent: f.field(s.literal("increment")),
  }),
]);

export function parseCounterForm(formData: FormData) {
  return s.parse(Schema, formData);
}
