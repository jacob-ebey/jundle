// Fixture for the stack-interceptor test: the throw is on
// line 5, and the Error is created at column 9 (1-based),
// i.e. generated position (4, 8) 0-based.
export function boom() {
  throw new Error("boom");
}
