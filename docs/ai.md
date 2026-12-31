# Changing designs with AI

Describe a change in words, or paste a picture of a design, and the [desktop editor](editor.md) asks OpenAI to make it on the canvas. It works on text you type and images you paste. There is no voice input. The web editor has no AI chat.

## Set up the chat

Start the editor with your OpenAI API key in its environment:

```sh
OPENAI_API_KEY=sk-… kann-was design.kw
OPENAI_API_KEY=sk-… just run-app design.kw   # from a checkout
```

The editor reads the key once at startup and keeps it in memory only: never in a file, the design or the logs. Without it, the chat says how to set it and sends nothing. The chat's header shows the model it asks next to the OpenAI pill. The model is `gpt-6.2-sol` ([OpenAI's model page](https://developers.openai.com/api/docs/models/gpt-6.2-sol)), and `OPENAI_MODEL` picks another one that supports Structured Outputs on the Responses API.

## Ask for a change

Open the chat with **Ask AI** in the bottom bar, the sparkle button beside a selection, or Ctrl+J (⌘J on macOS). Write what you want and press Enter. Shift+Enter starts a new line:

- "Make the sun amber and a bit bigger"
- "Add a caption under the hill"
- "Use our accent color for the title": the title then refers to the [design token](design-files.md#tokens-and-components), such as `colors.accent`, instead of getting a copy of its value
- "Which fonts does this design use?"

The line under the message field shows what a request is about: the selected layers, or the whole design when nothing is selected. Follow-ups such as "now make it bolder" work, because the chat sends the earlier turns about the open design with each request.

To build a design like a screenshot or a sketch of a screen, copy the image and paste it into the message field with ⌘V on macOS or Ctrl+V on Linux. A preview appears above your message, and its × removes it. Add words such as "Build me a design like this, with our colors", or send the image alone. The reply builds the image as a new frame of named, nested layers and text you can edit like any other, as one undo step. Photos, icons and gradients become placeholders or approximations, and the reply says which.

When the clipboard holds text as well as an image, as it does after copying from a document, the paste is text, as everywhere else. A message takes up to 8 PNG, JPEG, WEBP or still GIF images, each at most 10 MB and 20 MB together. The chat says why it refuses one. Pasted images stay in memory until you send them. Sending, or opening another design, drops them. They are never logged or written to the design.

## What leaves your computer

![Send passes OpenAI your message with its images, the earlier messages and replies without images, the design's layers and file name, and text you are typing on the canvas. The design's folder, other designs and files, and git history are not sent. The reply changes the open design in one undo step.](diagrams/ai-data.excalidraw.svg)

The editor sends nothing while you type. When you press Send, the editor sends OpenAI your message with the images pasted into it, the earlier messages and replies about this design, and a description of the design as it is at that moment. Images go only with the message they were pasted into: a follow-up such as "make the button green" sends text only, and the model then sees the design it built, not the image again. Paste the image again to compare against it.

The description holds the selected layers in full, every layer with its position and style (the top levels only, past 400 layers), and the text you are typing on the canvas. It names the design's file, but not its folder. Requests ask OpenAI not to store them (`store: false`).

## Stop a request or undo a change

While a request runs, the chat counts the seconds and the layers it is about show "AI is working…". You can keep working, and the round button stops the request. The reply then applies as one undo step: Undo in the chat, the toolbar's undo, or Ctrl+Z (⌘Z on macOS) on the canvas or in the empty message field take all of it back at once. With text in the field, Ctrl+Z undoes your typing instead. A question gets an answer and changes nothing. If OpenAI's operations don't fit the design, nothing changes, and the chat says why. AI edits stay unsaved until you save.

The editor doesn't apply a reply when you changed the design while it was on its way. That covers an edit, an undo, or another design you opened. It also doesn't apply a reply to a request you stopped. The chat says so, and you can send the request again. Selecting other layers doesn't count as a change. The chat can only change the design: it has no access to files, git or anything else on your computer.

## Try the chat without an API key

To try the chat without a key, start it on the example design with the recorded replies in [`examples/ai-mock.json`](../examples/ai-mock.json). The chat then shows **Mock replies** and makes no network request:

```sh
KANN_WAS_AI_MOCK=examples/ai-mock.json just run-app
```

Select the sun and send any message. The replies come in order, whatever you write: the sun turns amber, a caption appears, a question about fonts gets an answer, two slow replies let you try Stop and editing while a request runs, and the last one is OpenAI's rate limit.

[`examples/ai-mock-image.json`](../examples/ai-mock-image.json) does the same for images. Start a new design (Ctrl+N or ⌘N), copy [`examples/sign-in-reference.png`](../examples/sign-in-reference.png) and paste it into the chat. Any message then builds that phone sign-in screen as 10 layers, and the next one turns its button green:

```sh
KANN_WAS_AI_MOCK=examples/ai-mock-image.json just run-app
```
