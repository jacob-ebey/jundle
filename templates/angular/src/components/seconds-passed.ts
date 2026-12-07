import { afterNextRender, Component, signal } from "@angular/core";

@Component({
  selector: "app-seconds-passed",
  template: `({{ seconds() }}s)`,
})
export class SecondsPassed {
  seconds = signal(0);

  constructor() {
    // afterNextRender only runs in the browser, so the
    // interval never starts during SSR.
    afterNextRender(() => {
      const interval = setInterval(() => this.seconds.set(this.seconds() + 1), 1000);
      return () => clearInterval(interval);
    });
  }
}
