import 'package:flutter/foundation.dart';
import '../models/phase.dart';
import '../models/recipe.dart';
import '../models/recipe_step.dart';
import '../protocol/get_id_response.dart';
import 'preset_catalog.dart';

/// Lookup catalog for the Barista's **13 factory-reset ROM default slots**.
///
/// After a hardware factory reset (hold `<` + `>` for 3 s → Reset), the
/// machine's internal ROM repopulates its 13 default slots with an **all-zero**
/// 16-byte UUID (`00000000-0000-0000-0000-000000000000`) and a distinct
/// non-zero CRC-16 per built-in recipe. Because every factory slot shares the
/// same zero UUID, the CRC-16 is the only stable identity readable over BLE.
///
/// Every [Recipe] returned here carries a valid, deterministic **non-zero**
/// UUID v4 (either the matched [PresetCatalog] ID or a dedicated fixed factory
/// UUID) so saving a Loadout from a factory-reset machine and flashing it back
/// never writes an all-zero UUID.
///
/// This is distinct from erased EEPROM, where BOTH CRC and UUID are all `0x00`
/// or all `0xFF` (see [SlotIdPayload.classify]).
class FactorySlotCatalog {
  FactorySlotCatalog._();

  /// Hardware-verified factory ROM `CRC-16` → canonical Nespresso Barista title
  /// (captured from physical W545 / 4292 hardware post-reset).
  static const Map<int, String> factoryCrcMap = <int, String>{
    0xD32E: 'Café Viennois', // Slot 1  (OLED: Cafe Viennois)
    0xFCE1: 'Latte Macchiato', // Slot 2
    0xB582: 'Cappuccino', // Slot 3
    0x57F3: 'Latte Art', // Slot 4
    0xA16E: 'Flat White', // Slot 5
    0xB525: 'Espresso on Ice Macchiato', // Slot 6
    0x9D52: 'Iced Frappé', // Slot 7  (OLED: Iced Frappe)
    0xEE47: 'Iced Nitro', // Slot 8
    0x4909: 'Espresso Con Panna', // Slot 9
    0xA4D3: 'Mocha Viennois', // Slot 10 (OLED: Mocha Viennois-Step 1, 2-step)
    0xEC5D: 'Mocha', // Slot 11
    0x5817: 'Hot Chocolate', // Slot 12
    0x6EF2: 'Hot Milk', // Slot 13
  };

  /// Complete [Recipe] models keyed by hardware-verified factory CRC-16.
  /// All UUIDs are guaranteed deterministic and non-zero.
  static final Map<int, Recipe> factoryRecipes = <int, Recipe>{
    // Slot 1: Café Viennois (OLED: Cafe Viennois)
    0xD32E: Recipe(
      id: 'f301b160-0001-4a00-8000-000000000001',
      name: 'Café Viennois',
      description:
          'Stock Barista classic: rich hot espresso softened with silky warm milk and crowned with whipped cream and cocoa.',
      category: 'Hot Coffee',
      tags: const ['Hot Coffee', 'Dairy'],
      phases: [
        Phase.clamped(speed: 2800, accel: 700, temp: 45, duration: 22),
        Phase.clamped(speed: 1300, accel: 500, temp: 65, duration: 16),
      ],
      ingredients: const [
        '1 Nespresso Lungo or Espresso capsule (40-110 ml)',
        '100 ml Cold whole milk (to MIN mark)',
        'Whipped cream and cocoa powder for garnish',
      ],
      instructions: const [
        'Insert the Barista whisk and pour 100 ml cold milk into the jug (to the MIN mark).',
        'Brew 1 espresso or lungo directly into a tall heat-proof glass or mug.',
        'Close the lid, select Café Viennois on the Barista, and press start.',
        'Pour the warm milk and light foam over the coffee.',
        'Top generously with whipped cream and finish with a dusting of cocoa powder.',
      ],
    ),

    // Slot 2: Latte Macchiato — reuse PresetCatalog
    0xFCE1: PresetCatalog.findByUuid('d4648f3a-7a66-4e51-bb3d-848ed1176709')!,

    // Slot 3: Cappuccino — reuse PresetCatalog
    0xB582: PresetCatalog.findByUuid('6450bd62-b706-44e7-8b67-7063ec64a492')!,

    // Slot 4: Latte Art
    0x57F3: Recipe(
      id: 'f304b160-0004-4a00-8000-000000000004',
      name: 'Latte Art',
      description:
          'Stock Barista microfoam profile tuned for glossy, pourable milk texture ideal for hearts, tulips, and rosettas.',
      category: 'Hot Coffee',
      tags: const ['Hot Coffee', 'Dairy'],
      phases: [
        Phase.clamped(speed: 3000, accel: 750, temp: 45, duration: 18),
        Phase.clamped(speed: 1500, accel: 550, temp: 62, duration: 20),
      ],
      ingredients: const [
        '100-150 ml Cold fresh whole milk',
        '1 Nespresso Espresso capsule (40 ml)',
      ],
      instructions: const [
        'Insert the whisk and add 100-150 ml cold whole milk into the Barista jug.',
        'Brew 1 espresso shot into a wide, rounded cappuccino cup.',
        'Select Latte Art and press start for fine, glossy microfoam.',
        'Gently swirl and tap the jug to pop surface bubbles before pouring.',
        'Pour steadily into the center of the crema, then lower the spout to draw your pattern.',
      ],
    ),

    // Slot 5: Flat White — reuse PresetCatalog
    0xA16E: PresetCatalog.findByUuid('af52e842-da9a-4fb8-a50c-449744b17123')!,

    // Slot 6: Espresso on Ice Macchiato
    0xB525: Recipe(
      id: 'f306b160-0006-4a00-8000-000000000006',
      name: 'Espresso on Ice Macchiato',
      description:
          'Stock Barista chilled layered classic: espresso poured over ice, topped with silky cold frothed milk.',
      category: 'Iced & Cold Coffee',
      tags: const ['Iced & Cold Coffee', 'Dairy', 'Cold Foam & Textures'],
      phases: [
        Phase.clamped(speed: 3400, accel: 900, temp: 0, duration: 30),
      ],
      ingredients: const [
        '3 Ice cubes (~90 g) in serving glass',
        '1 Nespresso Espresso capsule (40 ml)',
        '100 ml Cold fresh milk (to MIN mark in jug)',
      ],
      instructions: const [
        'Place 3 ice cubes (~90 g) in a tall glass and extract 1 espresso (40 ml) over the ice.',
        'Insert the whisk and pour 100 ml cold milk into the Barista jug (to the MIN mark).',
        'Close the lid, select Espresso on Ice Macchiato, and press start (cold, 0°C).',
        'Pour the chilled frothed milk slowly over the iced espresso to create distinct layers.',
      ],
    ),

    // Slot 7: Iced Frappé (OLED: Iced Frappe)
    0x9D52: Recipe(
      id: 'f307b160-0007-4a00-8000-000000000007',
      name: 'Iced Frappé',
      description:
          'Stock Barista iced coffee blend: chilled espresso aerated with ice inside the jug for thick frosty crema.',
      category: 'Iced & Cold Coffee',
      tags: const ['Iced & Cold Coffee', 'Cold Foam & Textures'],
      phases: [
        Phase.clamped(speed: 3800, accel: 1200, temp: 0, duration: 35),
      ],
      ingredients: const [
        '1 Nespresso Espresso capsule (40 ml)',
        '1 Ice cube (~30 g) inside the Barista jug',
        '3 Ice cubes (~90 g) in serving glass',
        'Optional: 100 ml cold milk or 1 tsp sugar',
      ],
      instructions: const [
        'Insert the whisk, brew 1 espresso (40 ml) into the Barista jug, and add 1 ice cube (plus optional sugar or cold milk).',
        'Close the lid, select Iced Frappé, and press start (cold vortex, 0°C).',
        'Place 3 ice cubes (~90 g) in a tall glass.',
        'Pour the chilled, frothy blend straight over the ice and serve immediately.',
      ],
    ),

    // Slot 8: Iced Nitro — reuse PresetCatalog UUID with canonical Nespresso prep
    0xEE47: PresetCatalog.findByUuid('f102fb85-4db6-4af5-d5e9-27651ca64802')!
        .copyWith(
      name: 'Iced Nitro',
      description:
          'Stock Barista nitro-style iced coffee: high-shear aeration with ice and cold water for a cascading velvety head.',
      ingredients: const [
        '3 Ice cubes (~90 g) directly in jug',
        '1 Nespresso Espresso capsule (40 ml)',
        '4 g Sugar (optional)',
        'Cold water up to the MAX mark directly in jug',
      ],
      instructions: const [
        'Insert the whisk and drop 3 ice cubes (~90 g) into the Barista jug.',
        'Brew 1 espresso (40 ml) over the ice and add optional 4 g sugar.',
        'Top up with cold water directly in the jug up to the MAX mark.',
        'Close the lid, select Iced Nitro, and press start.',
        'Pour immediately into a tall glass to watch the cascading crema settle.',
      ],
    ),

    // Slot 9: Espresso Con Panna — reuse PresetCatalog
    0x4909: PresetCatalog.findByUuid('f105fb85-4db6-4af5-d5e9-27651ca64805')!,

    // Slot 10: Mocha Viennois (OLED: Mocha Viennois-Step 1, 2-step recipe!)
    0xA4D3: PresetCatalog.findByUuid('c8816c93-6893-4be9-a561-148fe7f04037')!
        .copyWith(
      name: 'Mocha Viennois',
      description:
          'Stock Barista 2-step indulgence (OLED: Mocha Viennois-Step 1). Step 1 melts chocolate with milk; Step 2 pauses so you can add espresso/top-up and finish the velvety crown.',
      tags: const ['Multi-Step', 'Hot Coffee', 'Dairy'],
      steps: [
        RecipeStep(
          name: 'STEP 1',
          instruction:
              'Insert whisk, add 100 ml cold milk (MIN mark) and 2 dark chocolate squares (~15 g). Press start to melt and emulsify warm mocha base.',
          phases: [
            Phase.clamped(speed: 2000, accel: 600, temp: 62, duration: 30),
          ],
        ),
        RecipeStep(
          name: 'STEP 2',
          instruction:
              'Machine pauses after Step 1. Pour in 1 freshly brewed espresso (40 ml) or top up with chilled cream/milk, then press the center dial to finish texturing.',
          phases: [
            Phase.clamped(speed: 1400, accel: 500, temp: 67, duration: 20),
          ],
        ),
      ],
      ingredients: const [
        '100 ml Cold whole milk (to MIN mark)',
        '2 Squares dark chocolate (~15 g) or 1 tbsp cocoa powder',
        '1 Nespresso Espresso capsule (40 ml)',
        'Whipped cream and chocolate shavings for garnish',
      ],
      instructions: const [
        'Insert whisk and add 100 ml cold milk and dark chocolate squares into the Barista jug.',
        'Close the lid, select Mocha Viennois, and press start for Step 1 (OLED shows "Mocha Viennois-Step 1").',
        'When the machine beeps and enters PAUSE, open the lid and add 1 freshly brewed espresso shot (40 ml).',
        'Close the lid and press the center dial to run Step 2.',
        'Pour into a tall glass, top with whipped cream, and dust with cocoa or chocolate shavings.',
      ],
    ),

    // Slot 11: Mocha (first CRC ever captured on physical hardware: 0xEC5D!)
    0xEC5D: Recipe(
      id: 'f311b160-0011-4a00-8000-000000000011',
      name: 'Mocha',
      description:
          'Stock Barista dark chocolate mocha uniting melted cocoa, bold espresso, and warm silky milk foam.',
      category: 'Hot Coffee',
      tags: const ['Hot Coffee', 'Dairy'],
      phases: [
        Phase.clamped(speed: 2000, accel: 600, temp: 55, duration: 30),
        Phase.clamped(speed: 1400, accel: 500, temp: 67, duration: 25),
      ],
      ingredients: const [
        '100 ml Cold whole milk (to MIN mark)',
        '2 Squares dark chocolate (~15 g) or 1 tbsp cocoa powder',
        '1 Nespresso Espresso capsule (40 ml)',
      ],
      instructions: const [
        'Insert the whisk, pour 100 ml cold milk into the jug, and add dark chocolate squares (or cocoa powder).',
        'Brew 1 espresso shot (40 ml) into a mug.',
        'Close the lid, select Mocha, and press start to melt the chocolate and build fine foam.',
        'Pour the velvety chocolate milk over the espresso and enjoy.',
      ],
    ),

    // Slot 12: Hot Chocolate — reuse PresetCatalog
    0x5817: PresetCatalog.findByUuid('3de2e7cb-318a-4133-95b6-6b5e211c605d')!,

    // Slot 13: Hot Milk — reuse Warm Milk UUID with canonical title "Hot Milk"
    0x6EF2: PresetCatalog.findByUuid('f110fb85-4db6-4af5-d5e9-27651ca64810')!
        .copyWith(
      name: 'Hot Milk',
      description:
          'Stock Barista gently warmed milk heated smoothly to 65°C with minimal foam.',
    ),
  };

  static Map<int, String>? _testOverrides;

  /// Replaces the lookup table in tests (pass `null` to restore defaults).
  @visibleForTesting
  static void debugSetEntries(Map<int, String>? entries) {
    _testOverrides = entries;
  }

  static Map<int, String> get entries => _testOverrides ?? factoryCrcMap;

  /// All 13 stock factory [Recipe] models (each carrying a valid non-zero UUID).
  static Iterable<Recipe> get allRecipes => factoryRecipes.values;

  static bool _isAllZeroUuidString(String uuid) {
    final clean = uuid.replaceAll('-', '').trim();
    return clean.length == 32 && RegExp(r'^0+$').hasMatch(clean);
  }

  /// `isAllZeroUuid && crc != 0x0000 && crc != 0xFFFF`.
  static bool isFactoryRomSlot({required String? uuid, required int? crc}) {
    if (uuid == null || crc == null) return false;
    return _isAllZeroUuidString(uuid) && crc != 0x0000 && crc != 0xFFFF;
  }

  /// True when the UUID is the shared all-zero factory UUID (must never be
  /// used as a cache key for name resolution).
  static bool isAllZeroUuid(String? uuid) =>
      uuid != null && _isAllZeroUuidString(uuid);

  /// Raw canonical title (or test override value) for a factory CRC, if mapped.
  static String? lookup(int crc) => entries[crc & 0xFFFF];

  /// Resolves the complete [Recipe] model for a factory CRC (with a valid,
  /// deterministic non-zero UUID v4), or `null` for unknown CRCs.
  static Recipe? resolveRecipe(int crc) {
    final key = crc & 0xFFFF;
    if (_testOverrides != null) {
      final value = _testOverrides![key];
      if (value == null) return null;
      return PresetCatalog.findByUuid(value) ?? PresetCatalog.findByName(value);
    }
    final factory = factoryRecipes[key];
    if (factory != null) return factory;
    final value = factoryCrcMap[key];
    if (value == null) return null;
    return PresetCatalog.findByUuid(value) ?? PresetCatalog.findByName(value);
  }

  /// Canonical display name for a factory CRC, if mapped.
  static String? resolveName(int crc) {
    final key = crc & 0xFFFF;
    if (_testOverrides != null) {
      final value = _testOverrides![key];
      if (value == null) return null;
      return (PresetCatalog.findByUuid(value) ?? PresetCatalog.findByName(value))
              ?.name ??
          value;
    }
    return factoryCrcMap[key];
  }
}
