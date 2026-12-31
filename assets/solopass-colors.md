# solopass colors

The mark is a gate with two identical leaves. The gradient of a leaf begins at the tip of its arm and ends at its leg. The number after each color is its offset.

| Leaf | Stops |
|---|---|
| Upper | `#C6CBFF` at 0, `#7C86FF` at 0.3, `#4B45EE` at 0.68, `#3427C4` at 1 |
| Lower | `#FFD9B8` at 0, `#FF9068` at 0.3, `#FF4F62` at 0.68, `#CE2268` at 1 |

The leg of a leaf has a shadow where it passes behind the other leaf. The shadow is `#14062E` at an opacity of 0.78. Icons smaller than 48 pixels do not have a shadow.

| Use | Color |
|---|---|
| Top of the tile | `#171B26` |
| Bottom of the tile | `#0A0C12` |
| Wordmark on dark | `#FFFFFF` |
| Wordmark on light | `#0A0A0A` |

## Tray

The tray icon is the mark without the tile or the gradients. The color shows the state of the connection. There is a gap between the leaves, because the colors are difficult to separate at this size.

| State | Upper leaf | Lower leaf |
|---|---|---|
| Busy | `#E9B04A` | `#E9B04A` |
| Connected | `#4CC38A` | `#2B9A68` |
| Disconnected | `#797B80` | `#797B80` |

## Mono

A mono file uses `currentColor`, unless its name includes a background. If the SVG is inline, it has the color of the text around it. The mono mark also has a gap between the leaves.
