import { createSignal, onCleanup, onSettled } from "solid-js";

export default function SecondsPassed() {
  const [seconds, setSeconds] = createSignal(0);
  onSettled(() => {
    const interval = setInterval(() => setSeconds(seconds() + 1), 1000);
    onCleanup(() => clearInterval(interval));
  });
  return <>({seconds()}s)</>;
}
