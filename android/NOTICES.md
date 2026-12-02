# Third-party notices: Chirp for Android

The keyboard's upstream code, dictionaries and their licences are documented in
[keyboard/UPSTREAM.md](keyboard/UPSTREAM.md). This file lists what the Chirp app itself bundles.

## Inter 4.1

- What: the app's typeface (every Compose text style, the theme's `android:fontFamily`, the floating mic panel and the
  keyboard strip chrome). The HeliBoard key labels keep their own font.
- Source: <https://github.com/rsms/inter>, release `v4.1` (`InterVariable.ttf` and `InterVariable-Italic.ttf`,
  unmodified), bundled as `app/src/main/res/font/inter_variable.ttf` and `inter_variable_italic.ttf`, with
  `res/font/inter.xml` pinning weights 400 to 700. Chirp never downloads fonts at runtime.
- Licence: SIL Open Font License 1.1, copyright (c) 2016 The Inter Project Authors. The full text ships in the app as
  `app/src/main/res/raw/inter_ofl.txt`.
