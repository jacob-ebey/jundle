import { Component } from "@angular/core";
import { RouterLink } from "@angular/router";

import { Counter } from "../components/counter.ts";
import { SecondsPassed } from "../components/seconds-passed.ts";

@Component({
  selector: "app-about",
  imports: [Counter, RouterLink, SecondsPassed],
  template: `
    <main class="m-6 font-mono">
      <h1 class="text-4xl font-bold tracking-tight">About Jundle</h1>
      <p>The multi-graph bundler</p>
      <app-counter [initialCount]="0" />
      <a routerLink="/" class="mt-4 inline-block underline">
        Return home&nbsp;<app-seconds-passed />
      </a>
    </main>
  `,
})
export class About {}
