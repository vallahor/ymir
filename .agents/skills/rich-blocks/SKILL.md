---
name: rich-blocks
description: Load before a reply that draws data with a chart, plot, table or mermaid fence, when the spec is more than a few points or the fields and limits are unsure.
---
# Rich blocks in replies

A closed Markdown fence with the exact lowercase info word `chart`, `plot`, `table` or `mermaid`
draws as a figure in the reply. Text around the fence stays ordinary Markdown. If the block does
not decode, the user sees its source and the place of the error. The full contract is
`docs/skills/rich-blocks.md`.

## When to use one

| The user needs | Fence |
| --- | --- |
| A trend over time or an ordered x | `chart`: `line`, `area`, `sparkline` |
| A comparison of categories | `chart`: `bar` |
| Shares of one whole, few slices | `chart`: `pie` |
| A distribution of samples | `chart`: `histogram` |
| A correlation of two values | `chart`: `scatter` |
| A value per pair of categories | `chart`: `heatmap` |
| Layers of marks: a line with a limit rule and labels | `plot` |
| Exact values in three or more columns | `table` |
| A flow, a dependency graph or a message sequence | `mermaid` |

Do not use one:

- for one number, or for two or three short facts: write a sentence or a list;
- for code, a diff, a log or a command: use an ordinary fence;
- for data that you did not read or measure: never invent points to fill a figure;
- in a tool call, a brief to an agent, a commit message or a file, unless the user asks: the
  figure is for the person who reads the reply;
- to repeat what the text already says. Say the conclusion in one line, then show the figure.

## Rules for each block

- Close the fence. An open fence shows as source.
- `chart` and `plot` take one JSON object: double quotes, no comments, no trailing comma.
- Name the unit (`unit`, or the axis `label`). Give a series a `name` when there are two or more.
- Aggregate long data first. Do not paste thousands of points.

## Chart

`type`, and a `series` array of `{"name", "points": [[x, y], ...]}`. Optional: `title`, `x`, `y`,
`unit`, `legend`, and `stacked` (`bar` and `area` only, with the same x values in each series).

```chart
{"type":"line","title":"Latency","unit":"ms","x":{"type":"time"},
 "series":[{"name":"p50","points":[["2026-01-02T12:00:00Z",12.5],["2026-01-02T12:01:00Z",13.1]]},
           {"name":"p99","points":[["2026-01-02T12:00:00Z",40.2],["2026-01-02T12:01:00Z",38.7]]}]}
```

- An axis is `{"label", "type"}`. The types are `linear`, `log` (positive numbers), `time` (Unix
  seconds or an ISO 8601 text) and `category` (text; `categories` sets the order).
- `pie`: one series, the names on x and the values on y.
- `histogram`: `values` (the samples) in place of `series`; `bins` defaults to 20.
- `heatmap`: `x` and `y` each with `categories`; `values` has one row per y category.

```chart
{"type":"heatmap","x":{"categories":["Mon","Tue"]},"y":{"categories":["AM","PM"]},
 "values":[[3,6],[9,5]]}
```

## Plot

A `marks` array. Each mark has a `type` (`line`, `area`, `bar`, `point`, `rule`, `text`), a `data`
array of points, and an optional `label` and `color` (`accent`, `success`, `warning`, `danger`,
`muted`, `series1` to `series8`). The axes are those of a chart.

```plot
{"x":{"label":"Attempt"},"y":{"label":"Score"},"marks":[
 {"type":"line","color":"accent","data":[[1,2],[2,4],[3,3]]},
 {"type":"text","color":"muted","label":"Peak","data":[[2,4]]}]}
```

## Table

`columns` (each with a `name`, and optionally `align` and `type` `text` or `number`), `rows` with
one value per column, and an optional `caption`. CSV with a header line works too.

```table
{"columns":[{"name":"Region"},{"name":"Count","align":"right","type":"number"}],
 "rows":[["North",12],["South",7]],"caption":"Responses by region"}
```

## Mermaid

The first line is `flowchart` or `graph` with a direction (`TD`, `TB`, `BT`, `LR`, `RL`), or
`sequenceDiagram`. Other diagram types show as source. Keep the labels short.

```mermaid
flowchart LR
  A[Client] --> B{Cached?}
  B -->|yes| C[Reply]
  B -->|no| D[(Database)]
```

## Limits

| Item | Limit |
| --- | ---: |
| Figures per reply | 8 |
| Source of one fence | 64 KiB (`mermaid`: 8 KiB) |
| JSON nesting | 8 |
| Chart series / plot marks | 8 / 16 |
| Points per series or mark, after sampling | 2,048 |
| Table rows / columns | 500 / 16 |
| Name, label, cell or unit | 256 bytes |
| Chart title or table caption | 120 bytes |
| Histogram bins, heatmap side | 64 |
| Mermaid names / edges | 24 / 48 |
