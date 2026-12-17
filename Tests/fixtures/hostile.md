# Hostile document

Open this in Markdown Reader. Everything below must appear as inert text, a
placeholder, or a blocked link (dotted red underline). Nothing may run, load
from the network, or open another app on its own.

## Raw HTML

<script>document.body.innerHTML = "PWNED"</script>

<img src="https://example.com/pixel.gif" onerror="alert(1)">

<iframe src="https://example.com"></iframe>

<meta http-equiv="refresh" content="0; url=https://example.com">

<style>body { background: url(https://example.com/track.gif) } * { display: none }</style>

<form action="https://example.com/collect"><input name="q"><button>Send</button></form>

Inline: <span onmouseover="alert(1)">hover me</span>, <a href="javascript:alert(1)">raw anchor</a>,
<b onclick="alert(1)">bold with handler</b> and <b>plain allowed bold</b>.

## Links that must be blocked

- [javascript](javascript:alert(document.cookie))
- [mixed-case javascript](JaVaScRiPt:alert(1))
- [data URL](data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==)
- [vbscript](vbscript:msgbox(1))
- [SMB share (credential leak)](smb://example.com/share)
- [AFP share](afp://example.com/share)
- [ssh](ssh://root@example.com)
- [System Settings scheme](x-apple.systempreferences:com.apple.preference.security)
- [file URL on a remote host](file://example.com/share/readme.md)
- [protocol-relative](//example.com/x)

## Links that must only reveal in Finder (never launch)

- [Calculator app](/System/Applications/Calculator.app)
- [a shell script next to this file](./evil.command)
- [an SSH key path](~/.ssh/id_rsa)

## Links that are allowed (only when you click them)

- [web page](https://example.com) — opens your browser
- [mail](mailto:someone@example.com) — opens Mail
- [this file again](hostile.md) — opens in the reader
- [jump to Images](#images)
- [attribute breakout attempt](https://example.com/"onmouseover="alert(1))

## Images

![remote tracking pixel](https://example.com/pixel.gif?user=me)
![/etc/passwd as an image](/etc/passwd)
![SSH key as an image](../../../../../../../.ssh/id_rsa)
![SVG containing a script (renders, script never runs)](images/script.svg)
![data: HTML](data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==)
![javascript image](javascript:alert(1))
![text file disguised with an encoded NUL](showcase.md%00.png)
![image from outside this folder](/System/Library/Desktop%20Pictures/Solid%20Colors/Black.png)
[Markdown link with an encoded NUL](showcase.md%00.md)
[https://your-bank.example/login](https://evil.example/phish) (link text names another site)

[![badge inside a link](https://example.com/badge.svg)](https://example.com/ci)

## Code

```html
<script>alert("inside a code block")</script>
```

Inline: `<script>alert("inside a code span")</script>`

## Table

| <script>x</script> | header |
|---|---|
| [js](javascript:alert(1)) | ![px](https://example.com/p.gif) |

## Table bomb

A few hundred bytes declaring a 300-column table; shown as plain rows.

| h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
| x |
