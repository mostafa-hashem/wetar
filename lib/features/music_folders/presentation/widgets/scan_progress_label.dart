import 'package:wetar/l10n/app_localizations.dart';

import '../../domain/music_folder_models.dart';

extension ScanProgressLabel on ScanProgress {
  String localizedLabel(AppLocalizations l10n) {
    if (isSaving) return l10n.foldersSavingScan;
    if (totalCount == 0) return l10n.foldersScanning;
    return l10n.foldersScanProgress(
      currentFolderName,
      processedCount,
      totalCount,
    );
  }
}
