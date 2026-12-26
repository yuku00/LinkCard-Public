#!/usr/bin/env python3
"""Complete native unit suite; fixed 1200s budget includes simulator readiness."""
from native_test_runner import NativeRunner

selections = [
    '-only-testing:LinkCardTests/MistEffectLifecycleTests',
    '-only-testing:LinkCardTests/BLEConnectionPresentationTests',
    '-only-testing:LinkCardTests/MistBlurStoreTests',
    '-only-testing:LinkCardTests/WorkbenchPresentationTests',
    '-only-testing:LinkCardTests/FrameCodecTests',
    '-only-testing:LinkCardTests/FusionPresentationTests',
    '-only-testing:LinkCardTests/PN532IdentifyTests',
    '-only-testing:LinkCardTests/TagTransferTests',
    '-only-testing:LinkCardTests/LocalCardTests',
    '-only-testing:LinkCardTests/BackupTests',
    '-only-testing:LinkCardTests/CardStructureTests',
    '-only-testing:LinkCardTests/OrganizationTests',
    '-only-testing:LinkCardTests/PhotoEditorTests',
    '-only-testing:LinkCardTests/KnownKeyVaultTests',
    '-only-testing:LinkCardTests/ReaderStudioTests',
]
result = NativeRunner('unit', 1200, 'mist-uikit-result.json').run(
    selections, 'MistLifecycle.xcresult', 'mist-uikit-tests.log', 'build/UnitDerivedData')
# No second simulator may start if cleanup could not be verified.
if result['runner']['cleanup'] != 'complete':
    raise SystemExit(1)
