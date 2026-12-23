# 0009: Display identity and optional playback routing

Date: 2026-12-23. Status: proposed.

## Context

[Two identical USB-C displays](../discoveries/dcp-display-audio.md#2026-12-23--two-usb-c-displays-on-macos-2721)
had distinct audio outputs, but restoring one could silence the other. Identifying a
display and deciding where to play audio are separate problems.

## Decisions

- **Match by audio UID, not by name or list position.** Combine AppleCLCD2 and
  IOMobileFramebufferShim records. Keep the original record when both
  services agree on the UID, vendor and model and their serials match. If either
  serial is missing, require exactly one online display of that vendor and model.
  Conflicting serials or multiple records within a service remain ambiguous. Store aliases in local
  preferences and exclude them from diagnostic logs.
- **Keep routing opt-in and separate from screen repair.** A user may want working
  audio without blanking a screen. Wait for the display settle window to
  end and require two silent verdicts at least 10 seconds apart. Probe alternatives
  in parallel on confirmation so multiple slow receivers do not add up their
  timeouts. Only use a working alternative from that same check. Recheck the current selection so a
  slow probe does not override a newer choice. Suppress repair of the displaced pin
  only while its replacement is active. Unrelated output changes preserve the
  original repair policy. Remember the original and replacement UIDs locally
  across relaunches and chained switches. Continue monitoring a pinned display
  alongside the active output when the user selected the latter independently.
- **Try one rate change per manual selection.** When the chosen display is silent,
  switching between 44.1 and 48 kHz may restore it without cycling the screen.
  Verify playback with a fresh probe: a successful property write does not prove
  the clock advanced. The new rate persists. Never repeat the change on a timer,
  since that could repeatedly interrupt the other output.
