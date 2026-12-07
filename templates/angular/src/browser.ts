"use client-entry";

import "@angular/compiler";
import { enableProdMode, provideZonelessChangeDetection } from "@angular/core";
import { bootstrapApplication, provideClientHydration } from "@angular/platform-browser";
import { provideRouter } from "@angular/router";

import { App, routes } from "./app.ts";

if (import.meta.env.PROD) enableProdMode();

bootstrapApplication(App, {
  providers: [provideZonelessChangeDetection(), provideRouter(routes), provideClientHydration()],
});
