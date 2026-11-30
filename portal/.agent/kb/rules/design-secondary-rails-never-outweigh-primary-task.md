# Secondary rails never outweigh the primary task

## Rule

A fixed-width secondary rail may appear beside a task only when the remaining primary
column is visibly wider. Otherwise, keep one column and place the rail after the task.

An interactive control or read-only current setting is part of the task, even when it
shares a rail with help. Never hide that state with the rail. Below the split, keep the
setting in document flow after the primary table or list and hide only optional
explanatory content.

Move every rail-dependent behavior at the same breakpoint: grid tracks, sticky
positioning, ordering, top margins, and visibility. A rail that becomes sticky or visible
before its grid splits recreates the same imbalance in a different form.

Use the grid gap and content alignment to separate a reading rail from the
primary task. Do not draw a full-height vertical divider between them; it turns
help and recent activity into a boxed column and adds a hard edge that carries
no state or grouping meaning.

A rail's length follows the same hierarchy. A list rail beside a primary list is a
short digest: five rows by default, growing only as far as the primary column so
neither column leaves an empty gap under itself, and paging past that. It never
pages ten or more rows into a short page. Worked example: `RunbooksLive`'s
`executions_page_size/1` sizes the executions rail from the runbook rows beside it.

## Why

Console pages already lose viewport width to navigation. Splitting a `22rem` or `340px`
rail at `lg` can leave the task with less usable space than explanatory or decision
content. That reverses the page hierarchy and makes forms, code lines, and records feel
cramped at ordinary laptop widths.

## Good

```heex
<div class="grid grid-cols-1 xl:grid-cols-[minmax(0,1fr)_22rem]">
  <main>...</main>
  <aside class="mt-10 space-y-8 xl:mt-0 xl:sticky xl:top-6">...</aside>
</div>
```

At the narrowest split viewport, confirm the task is still wider than the rail. At the
viewport immediately below it, confirm the task leads and the rail stacks without
overflow or an ordering jump.

## Bad

```heex
<div class="lg:grid lg:grid-cols-[minmax(0,1fr)_22rem]">
  <main>...</main>
  <aside class="border-l pl-8 lg:sticky lg:top-6">...</aside>
</div>
```

The breakpoint name alone does not guarantee enough content width once console chrome,
container padding, and the inter-column gap are subtracted.

## Sweep

Search LiveView and component templates for fixed secondary tracks such as `22rem` and
`340px`, especially those introduced at `lg`. Inspect each layout rather than replacing
breakpoints blindly: peer columns and intentionally narrow task surfaces are different
patterns. Also inspect breakpoint-hidden rail wrappers that contain a form, gated
setting, or current account value; those controls must remain reachable below the split.

## Enforcement

Review-enforced. Available task width depends on the surrounding shell and cannot be
reliably inferred from a class string. Browser verification must cover the narrowest
two-column viewport and one viewport below the split, on both short and long states.
