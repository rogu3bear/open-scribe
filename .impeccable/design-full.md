---
name: Open Scribe
description: A Mac reading workspace for recorded conversations.
colors:
  primary: "#70547E"
  ocean: "#305F7B"
  grove: "#37634F"
  clay: "#854F3B"
  slate: "#4C5C74"
typography:
  display:
    fontFamily: "SF Pro, sans-serif"
    fontSize: "24px"
    fontWeight: 600
  title:
    fontFamily: "SF Pro, sans-serif"
    fontSize: "24px"
    fontWeight: 600
  body:
    fontFamily: "SF Pro, sans-serif"
    fontSize: "15px"
    fontWeight: 400
  action:
    fontFamily: "SF Pro, sans-serif"
    fontSize: "14px"
    fontWeight: 600
rounded:
  control: "9px"
  turn: "10px"
spacing:
  inline: "7px"
  row: "14px"
  gutter: "28px"
components:
  button-primary:
    backgroundColor: "{colors.primary}"
    textColor: "#FFFFFF"
    rounded: "{rounded.control}"
    typography: "{typography.action}"
---
# Open Scribe

## Overview
Use the system sidebar, unified toolbar and standard controls. Keep the meeting title and passages on one reading axis, with the transport anchored below.

## Colors
Follow the Mac’s appearance and Increase Contrast settings. Use system label colors on the text background, window background for the transport and sheets, and native sidebar selection. The accent marks actions and elapsed audio. A quieter companion hue appears only on numbered speaker badges. Keep the playhead, timecodes and names readable without color.

| Accent | Light | Dark | Companion light | Companion dark |
| --- | --- | --- | --- | --- |
| Plum | #70547E | #C8AFD6 | #506644 | #B7C8A4 |
| Ocean | #305F7B | #99C6DD | #805537 | #DFB799 |
| Grove | #37634F | #99CDB7 | #814C61 | #DAB0BF |
| Clay | #854F3B | #E0B49E | #396368 | #9FC9CE |
| Slate | #4C5C74 | #B4C3DB | #735C37 | #D5C3A1 |

System red indicates active recording, orange marks warnings and green confirms language availability. Always include a symbol and a label. See Sources/UI/Theme.swift and the contrast checks in Checks/Render.swift.

## Typography
Set the meeting title in SF Pro semibold at 24 points and use 15 points with 4 points of extra line spacing for spoken text and notes. Use tabular timecodes.

## Layout
Start at 1160 × 760 points. Allow a collapsible 200–340 point sidebar. Center a 770 point reader with 28 point insets. Stack speaker metadata above the passage in narrow panes or for long names.

## Elevation & Depth
Use tonal separation, thin rules and a faint speaker tint to mark the current turn. Reserve native sheets for bounded editing tasks.

## Shapes
Use system control shapes and a 10 point corner radius on the active turn.

## Components
The waveform uses one accent and places a contrasting playhead over the current time. Timecodes seek directly to the turn. Follow mode scrolls the active passage into view over 220 ms and respects Reduce Motion. Recording uses elapsed time, a microphone meter and explicit source status.

The menu bar mark is three strokes of a voice followed by three lines of type, always on a 22 × 16 pt monochrome canvas so neighboring items never move. Recording inverts it into a filled tile: the strokes follow the sound in five steps and a line turns solid for each of the first three passages. Working writes the lines in from top to bottom with the measured progress and leaves them faint when the total is unknown. An interrupted source shows the warning triangle. Nothing loops, and with Reduce Motion the strokes stay still.

The meeting offer is a 350 pt panel in the top-right corner, above full-screen calls. It never takes focus. It names the app using the microphone, asks one question and gives two answers. It fades in once, says when a start fails and leaves on its own.

## Do's and Don'ts
- Keep personal notes separate from generated content.
- Show a name and number with the speaker color.
- Never bring the app forward to announce progress or completion.
