# Rich blocks in replies

Put data in a closed Markdown fence with the exact lowercase info word `chart`, `plot`, or
`table`. Text around the fence is ordinary Markdown. The client shows source while the fence
is open or when `--no-rich-blocks` is set. If decoding fails, it keeps the source and shows
where the error is. **Copy** on a drawn block copies the source inside the fence.

## Chart

Use a JSON object with `type` and, except for `histogram` and `heatmap`, a `series` array.
Each series has a `points` array and can have a `name`. A point has two coordinates, `[x, y]`.
The `title`, `x`, `y`, `unit`, and `legend` fields are optional. The legend is on by default
for two or more series. Set `stacked: true` only for `bar` and `area`; use the same x coordinates
in the same order for each stacked series.

```chart
{"type":"line","title":"Latency","x":{"type":"time","label":"Time"},
 "y":{"label":"ms"},"series":[{"name":"p50","points":[[1700000000,12.5],[1700000060,13.1]]}]}
```

Chart types: `line`, `area`, `bar`, `scatter`, `pie`, `sparkline`, `histogram`, `heatmap`.

- An axis object can have `label` and `type`. `linear` is the usual default; `log` takes
  positive numbers, and `time` takes Unix seconds or an ISO 8601 date or date-time string
  (for example `2026-01-02` or `2026-01-02T12:34:56Z`). A date-time without an offset uses UTC.
- A `category` axis takes string coordinates. Labels are collected in first occurrence order
  unless the axis has an explicit `categories` array. If given, that array sets the order and
  every category used must be in it. `categories` implies `type: "category"` if `type` is absent.
- `pie` uses exactly one series, with category names on x and slice values on y.
- `histogram` uses a `values` array of samples instead of series. `bins` defaults to 20.
- `heatmap` uses categorical x and y axes with explicit `categories` arrays. `values` has
  one row per y category and one entry per x category, in the order of the arrays.

```chart
{"type":"pie","series":[{"points":[["Read",8],["Write",2]]}]}
```

```chart
{"type":"histogram","values":[3.2,3.4,3.4,4.0,4.3,5.1],"bins":4}
```

```chart
{"type":"heatmap","x":{"categories":["Mon","Tue"]},"y":{"categories":["AM","PM"]},
 "values":[[3,6],[9,5]]}
```

## Plot

Use a JSON object with a `marks` array. Each mark has a `type` and a `data` array of points.
Optional `x` and `y` use the same axis objects as charts. Marks are `line`, `area`, `bar`,
`point`, `rule`, or `text`. A mark can have a `label` and a `color`. Colors are `accent`,
`success`, `warning`, `danger`, `muted`, and `series1` through `series8`.

```plot
{"x":{"label":"Attempt"},"y":{"label":"Score"},"marks":[
 {"type":"line","color":"accent","data":[[1,2],[2,4],[3,3]]},
 {"type":"text","color":"muted","label":"Peak","data":[[2,4]]}
]}
```

## Table

Use a JSON object with `columns` and `rows`, and optionally `caption`. Each column needs a
`name`. Its `align` can be `left` (the default), `right`, or `center`. Its `type` can be
`text` (the default) or `number`. Every row has exactly one value per column. Text columns
accept strings, numbers, booleans, and null; number columns accept numbers and null. Null
shows as an empty cell.

```table
{"columns":[{"name":"Region"},{"name":"Count","align":"right","type":"number"}],
 "rows":[["North",12],["South",7]],"caption":"Responses by region"}
```

Alternatively, put CSV in the fence. The first record is the header. Each record has the
same number of columns. Use double quotes around fields with commas, quotes, or line breaks;
write a double quote as two double quotes inside a quoted field.

```table
Region,Count
"North, central",12
South,7
```

## Limits

| Item | Limit |
| --- | ---: |
| Source bytes in one fence | 64 KiB |
| JSON nesting depth | 8 |
| Chart series | 8 |
| Points per series or mark, or histogram samples, after sampling | 2,048 |
| Plot marks | 16 |
| Table body rows | 500 |
| Table columns | 16 |
| Cell, column name, series name, category, axis or mark label, or unit | 256 bytes |
| Chart title or table caption | 120 bytes |
| Histogram bins | 1–64 |
| Heatmap side or axis categories | 64 |

The parser drops non-finite points and histogram samples. When the data has more than 2,048
valid points or samples, it retains up to 2,048: line, area, and sparkline data keep bucket
extremes; other series, marks, and histogram samples use a stride. Other limit errors leave
the source visible. The timeline draws at most eight rich fences per reply; further fences
stay as source. A table shows at most eight body rows at once; scroll over it to see more.
