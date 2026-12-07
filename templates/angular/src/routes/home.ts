import { Component } from "@angular/core";
import { RouterLink } from "@angular/router";

import { Counter } from "../components/counter.ts";

@Component({
  selector: "app-home",
  imports: [Counter, RouterLink],
  template: `
    <main class="m-6 font-mono">
      <h1 class="text-4xl font-bold tracking-tight">Jundle Angular</h1>
      <p>Hello world!</p>
      <app-counter [initialCount]="0" />
      <a routerLink="/about" class="mt-4 inline-block underline">About page</a>
    </main>
  `,
})
export class Home {}
