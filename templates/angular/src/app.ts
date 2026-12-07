import { Component } from "@angular/core";
import { RouterOutlet, type Routes } from "@angular/router";

@Component({
  selector: "app-root",
  imports: [RouterOutlet],
  template: `<router-outlet />`,
})
export class App {}

export const routes: Routes = [
  {
    path: "",
    title: "Jundle Template",
    loadComponent: () => import("./routes/home.ts").then((m) => m.Home),
  },
  {
    path: "about",
    title: "About | Jundle Template",
    loadComponent: () => import("./routes/about.ts").then((m) => m.About),
  },
];
