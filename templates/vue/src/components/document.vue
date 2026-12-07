<script setup lang="ts">
import type { Component } from "vue";

// Asset URLs for the built client entry and stylesheet. The
// url imports emit both into the client bundle and evaluate
// to their fingerprinted paths, so no manifest lookup is
// needed at runtime.
import browserUrl from "../browser.ts" with { type: "url" };
import stylesUrl from "../styles.css" with { type: "url" };

defineProps<{
  title: string;
  nonce: string;
  page: Component;
}>();
</script>

<template>
  <html lang="en">
    <head>
      <meta charset="utf8" />
      <meta name="viewport" content="width=device-width, initial-scale=1.0" />
      <title>{{ title }}</title>
      <link rel="stylesheet" :href="stylesUrl" :nonce="nonce" />
    </head>
    <body>
      <div id="app"><component :is="page" /></div>
      <script type="module" :src="browserUrl" :nonce="nonce"></script>
    </body>
  </html>
</template>
