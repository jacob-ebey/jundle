"use client";

import { useEffect, useState } from "react";

export function SecondsPassed() {
  const [seconds, setSeconds] = useState(0);

  useEffect(() => {
    const interval = setInterval(() => setSeconds((s) => s + 1), 1000);
    return () => clearInterval(interval);
  }, [setSeconds]);

  return <span>{seconds}</span>;
}
