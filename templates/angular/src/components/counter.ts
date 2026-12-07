import { Component, signal } from "@angular/core";

@Component({
  selector: "app-counter",
  inputs: ["initialCount"],
  template: `
    <div
      class="counter -mx-4 mt-4 rounded-sm border border-dashed border-sky-400 p-4 [font-variant-numeric:tabular-nums]"
    >
      <div>Count: {{ count() }}</div>
      <button
        type="button"
        class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
        (click)="count.set(count() - 1)"
      >
        Decrement
      </button>
      <button
        type="button"
        class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
        (click)="count.set(count() + 1)"
      >
        Increment
      </button>
    </div>
  `,
})
export class Counter {
  initialCount = 0;
  count = signal(0);

  ngOnInit() {
    this.count.set(this.initialCount);
  }
}
