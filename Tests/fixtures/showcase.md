# Markdown Reader showcase

A tour of what the reader renders. Use the outline in the sidebar to jump
around, **⌘F** to search, and **⌘+ / ⌘− / ⌘0** to zoom.

## Text

Plain text with **bold**, *italic*, ***both***, ~~strikethrough~~, `inline code`,
and a [link to example.com](https://example.com). Autolinks work too:
https://www.example.com.

A line ending with a backslash\
forces a hard break. Inline HTML is limited to a few safe tags:
press <kbd>⌘</kbd> + <kbd>F</kbd>, H<sub>2</sub>O, x<sup>2</sup>.

## Lists

- Unordered item
- Another item
  - Nested item
    - Deeper item
- Back to the top level

1. First
2. Second
3. Third

A separate list can start at any number:

5. A list that starts at five
6. And continues

- [x] Write the renderer
- [x] Lock down the web view
- [ ] Take over the world

## Quotes

> Markdown is intended to be as easy-to-read and easy-to-write as is feasible.
>
> > Nested quotes work as well.

## Code

```swift
struct Greeting {
    let name: String
    func render() -> String { "Hello, \(name)!" }
}
```

```
Plain preformatted text keeps    its    spacing,
including box drawing:  ┌──┐
                        └──┘
```

## Tables

| Feature        | Supported | Notes                          |
|:---------------|:---------:|-------------------------------:|
| Tables         | ✓         | with column alignment          |
| Task lists     | ✓         | rendered as checkboxes         |
| Remote images  | ✗         | blocked, shown as placeholders |
| Footnotes      | ✗         | not parsed by Foundation       |

## Images

A local SVG next to this file:

![Pipeline diagram](images/diagram.svg)

A remote image (never loaded; click the placeholder to open it in a browser):

![Remote logo](https://example.com/logo.png)

## Links

- [Jump back to Text](#text)
- [Open the hostile test document](hostile.md)
- [Reveal the images folder in Finder](images/)

---

That's it.
