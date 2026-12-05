# Encore Sans

The subtitle font for the "Encore Sans" style, in `Resources/Fonts`. It's Inter (SIL Open Font
License 1.1, no reserved font name) made static and reshaped by `build.py`:

- Regular at weight 680 and Bold at 880, optical size 20, no extra tracking, and 1.33 em vertical metrics (so libass draws it at full size)
- the compact f everywhere, and in italics the upright one slanted (no tail below the baseline), with a little room after it
- the top of the t cut on a slant
- renamed Encore Sans (Regular, Italic, Bold, Bold Italic)

To rebuild, put Inter's variable fonts (`Inter.ttf` and `Inter-Italic.ttf` from
github.com/google/fonts, `ofl/inter`) in a folder, then:

```bash
python3 -m venv /tmp/fontenv && /tmp/fontenv/bin/pip install fonttools
/tmp/fontenv/bin/python scripts/encore-sans/build.py <inter-folder> Resources/Fonts
```
