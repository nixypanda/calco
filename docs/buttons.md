# Button System

Buttons go through `frontend-web/src/Ui/Button.elm`: `textButton` for labels
and `iconButton` for icon-only. The look is
[design-spec §6.3](../../co-design/design-spec.md), and when to bypass them is
in the [family web rules](../../co-design/web.md#buttons).

`ButtonConfig` takes `tone`, `width`, `label`, `onPress`, `submitState`,
`submittingLabel` and `trailing`. `iconButton` is a 44 px circle; pass
`onPress = Nothing` to disable it.

| Tone | Background | Text | Border | For |
|------|-----------|------|--------|-----|
| `Primary` | `accent` | `onAccent` | none | the one main action (Save, Create) |
| `Soft` | `accentSoft` | `accentInk` | none | links and secondary actions (Details, Add food) |
| `Ghost` | transparent | `accentInk` | 1px `divider` | beside a primary (Cancel, Choose photos) |
| `Destructive` | `dangerSolid` | `onDanger` | none | Delete, Confirm |
| `DestructiveGhost` | `card` | `dangerFg` | 1px `dangerFg` | Remove photo, Logout |

Content-width Soft and Ghost labels start at the left; full-width buttons are
centred. Widths: `ContentWidth`, `ResponsiveWidth` (fills on phone only),
`FullWidth`. Submit states: `Idle`, `Submitting` (shows `submittingLabel`),
`Disabled`, `Submitted`.

## Outside the system

| Component | Why |
| --- | --- |
| Choose photos (`Component/ChatAttachments.elm`) | needs a hidden file input inside a `label`; phones offer the camera from it |
| Macro mode toggle (`Page/Diary/Day.elm`) | an unstyled text tap target on purpose |
| Log row (`Page/Diary/Day.elm`) | multi-element label |
| Scope segments (`Page/Food/Search.elm`) | a toggle group |
| Calendar day (`Page/Diary/Calendar.elm`) | grid cell with `aria-pressed` and a dot |
| Profile initial (`View/Chrome.elm`) | a letter in a circle; `iconButton` takes an icon |
| AI item (`View/Chrome.elm`) | Ringo's face, set apart from the page links |
| Card row (`Page/AssistantChat.elm`) | multi-element label |
| Update banner (`View/Chrome.elm`) | two-part label |
