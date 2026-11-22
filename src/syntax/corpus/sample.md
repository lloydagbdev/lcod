# Syntax corpus

A Markdown sample written for the syntax test. It has headings of several
levels, lists, quotes, fenced blocks, tables and links.

## Text and emphasis

Ordinary paragraphs mix *emphasis*, **strong text**, ***both***, ~~struck
text~~ and `inline code`. An escape such as \* is not emphasis. A hard break
ends a line with two spaces  
like this.

> A quotation can hold a paragraph.
>
> > And a nested quotation, with `code` in it.
>
> - a list inside a quote
> - a second item

## Lists

1. First ordered item
2. Second ordered item
   - nested bullet
   - another bullet with **strong**
3. Third item

- unordered one
- unordered two
  - deeper
    - deepest
- [ ] an open task
- [x] a finished task

## Links and images

A [link](https://example.com/path?q=1&r=2 "Title") and an autolink
<https://example.com/auto>. A reference link [ref] and a footnote[^1].
An image: ![alt text](image.png "An image").

[ref]: https://example.com/reference "Reference title"

## Code

Inline `const x = 1;` and a fenced block:

```zig
const std = @import("std");

pub fn main() !void {
    std.debug.print("hello {s}\n", .{"world"});
}
```

A block without a language:

```
plain text, no colours
second line
```

## Tables

| Command | Key     | Notes              |
|---------|:-------:|-------------------:|
| open    | `Ctrl+O`| picks a file       |
| save    | `Ctrl+S`| writes the buffer  |
| quit    | `Alt+Q` | asks about unsaved |

## Rules and headers

---

Setext heading
==============

Another setext
--------------

## HTML in Markdown

<div class="note">
  <p>Inline HTML is allowed.</p>
</div>

---

[^1]: A footnote with a [link](https://example.com/note).
