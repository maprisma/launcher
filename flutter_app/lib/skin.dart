/// App Skins come from the kit (`package:maprisma_ui/skin.dart`); this file
/// keeps the app's `applySkinToTheme` with Launcher's tweaks (kit README,
/// "App Skins").
library;

import 'package:flutter/material.dart';
import 'package:maprisma_ui/skin.dart';

import 'theme.dart' show Corners;

export 'package:maprisma_ui/skin.dart';

/// Applies a non-native app skin to [base]; returns [base] unchanged for `'native'`.
///
/// Leaves window/card colors opaque so `withWindowAlpha` composes cleanly on top.
ThemeData applySkinToTheme(ThemeData base, String? skin, {double? radius}) => applySkin(
  base,
  skin,
  radius: radius ?? base.extension<Corners>()?.radius ?? 12,
  tweaks: const SkinTweaks(recipe: SkinRecipe.compact, inputs: SkinInputs.fillAndFocus),
);
