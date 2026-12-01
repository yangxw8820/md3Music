import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import 'package:md3music/core/glass/glass_layer.dart';
import 'package:md3music/core/glass/glass_mode.dart';
import 'package:md3music/core/glass/glass_style.dart';

void main() {
  testWidgets('启动前两帧不挂玻璃宿主，随后才挂载', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GlassLayer(
          enabled: true,
          tier: GlassTier.standard,
          child: const Scaffold(body: Text('startup-content')),
        ),
      ),
    );
    expect(find.byType(prism.LiquidGlassHost), findsNothing);

    await tester.pump();
    expect(find.byType(prism.LiquidGlassHost), findsNothing);

    await tester.pump();
    expect(find.byType(prism.LiquidGlassHost), findsOneWidget);
  });

  testWidgets('Windows等待原生首帧提交信号才挂玻璃宿主', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    resetWindowsGlassStartupGateForTesting();
    try {
      setLiquidGlassEnabled(true);
      expect(kLiquidGlassEnabled.value, isFalse);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => ValueListenableBuilder<bool>(
            valueListenable: kLiquidGlassEnabled,
            builder: (context, enabled, _) => GlassLayer(
              enabled: enabled,
              tier: GlassTier.standard,
              child: child!,
            ),
          ),
          home: const Scaffold(body: Text('startup-content')),
        ),
      );
      expect(find.byType(prism.LiquidGlassHost), findsNothing);

      for (var frame = 0; frame < 4; frame++) {
        await tester.pump();
      }
      expect(find.byType(prism.LiquidGlassHost), findsNothing);
      expect(kLiquidGlassEnabled.value, isFalse);

      final message = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('firstFrameCommitted'),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'md3music/startup',
        message,
        null,
      );
      await tester.pump();
      expect(kLiquidGlassEnabled.value, isTrue);
      expect(find.byType(prism.LiquidGlassHost), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
      resetWindowsGlassStartupGateForTesting();
    }
  });
}
