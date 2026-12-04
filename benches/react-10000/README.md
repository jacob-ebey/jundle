# react-10000

Imported from [parcel-bundler/benchmarks](https://github.com/parcel-bundler/benchmarks/tree/main/benches/react-10000)
(itself forked from rolldown/benchmarks): 10,000 generated JSX components
plus their `node_modules` dependencies (~19k modules total).

Run with jundle:

```sh
pnpm run --filter react-10000 bench
```

Production bundle with source maps, cold builds in fresh processes
(startup included), median/min/max over timed runs after warmups.

Profile with phase breakdown:

```sh
pnpm run --filter react-10000 profile
```
