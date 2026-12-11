import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_theme.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/home_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_progress_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/compress_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/images_to_pdf_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/merge_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/organize_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/pdf_to_images_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/split_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const OfflinePdfToolboxApp());
}

/// Adapts [PigeonBackgroundJobBridge] to the domain [PlatformJobPort]
/// interface so [JobQueueController] stays decoupled from `adapters/` (ADR-001).
class PigeonPlatformJobPort implements PlatformJobPort {
  PigeonPlatformJobPort(this._bridge);

  final PigeonBackgroundJobBridge _bridge;

  @override
  Stream<PlatformJobEvent> get events => _bridge.events.map(
        (event) => switch (event) {
          JobProgressBridgeEvent(:final event) =>
            PlatformJobProgressEvent(event),
          JobCompletedBridgeEvent(:final result) =>
            PlatformJobCompletedEvent(result),
          JobFailedBridgeEvent(:final jobId, :final failure) =>
            PlatformJobFailedEvent(jobId: jobId, failure: failure),
          JobStatusChangedBridgeEvent(:final jobId, :final status) =>
            PlatformJobStatusChangedEvent(jobId: jobId, status: status),
        },
      );

  @override
  Future<void> enqueueJob(
    OperationRequest request, {
    OperationCredentials? credentials,
  }) =>
      _bridge.enqueueJob(request, credentials: credentials);

  @override
  Future<void> cancelJob(String jobId) => _bridge.cancelJob(jobId);

  @override
  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) =>
      _bridge.commitStagingToSaf(jobId, destinationTreeOrFileUri);

  @override
  Future<void> discardStaging(String jobId) => _bridge.discardStaging(jobId);

  @override
  Future<List<JobRecoveryMetadata>> getRecoveryRecords() =>
      _bridge.getRecoveryRecords();
}

/// Root application wiring Pigeon gateways, WorkManager job queue controller,
/// SAF/platform shell bridge, Material 3 themes, and all 6 MVP tool routes.
class OfflinePdfToolboxApp extends StatefulWidget {
  const OfflinePdfToolboxApp({
    super.key,
    this.gatekeeper,
    this.gatekeeperEngine,
    this.bridge,
    this.jobPort,
    this.jobController,
    this.shellClient,
  });

  final PdfGatekeeperGateway? gatekeeper;
  final PdfEngine? gatekeeperEngine;
  final PigeonBackgroundJobBridge? bridge;
  final PlatformJobPort? jobPort;
  final JobQueueController? jobController;
  final PlatformShellClient? shellClient;

  @override
  State<OfflinePdfToolboxApp> createState() => _OfflinePdfToolboxAppState();
}

class _OfflinePdfToolboxAppState extends State<OfflinePdfToolboxApp> {
  late final PdfGatekeeperGateway _gatekeeper;
  late final PdfEngine _gatekeeperEngine;
  late final PigeonBackgroundJobBridge _bridge;
  late final bool _ownsBridge;
  late final PlatformJobPort _jobPort;
  late final JobQueueController _jobController;
  late final bool _ownsJobController;
  late final PlatformShellClient _shellClient;

  @override
  void initState() {
    super.initState();
    _gatekeeper = widget.gatekeeper ?? PigeonPdfGatekeeperGateway();
    _gatekeeperEngine = widget.gatekeeperEngine ??
        PigeonGatekeeperAdapter(gateway: _gatekeeper);
    _ownsBridge = widget.bridge == null && widget.jobPort == null;
    _bridge =
        widget.bridge ?? PigeonBackgroundJobBridge(registerFlutterApi: true);
    _jobPort = widget.jobPort ?? PigeonPlatformJobPort(_bridge);
    _ownsJobController = widget.jobController == null;
    _jobController =
        widget.jobController ?? JobQueueController(jobPort: _jobPort);
    _shellClient = widget.shellClient ?? MethodChannelPlatformShellClient();
    unawaited(_restoreInterruptedJobs());
  }

  Future<void> _restoreInterruptedJobs() async {
    try {
      final records = await _jobPort.getRecoveryRecords();
      if (!mounted || records.isEmpty) return;
      _jobController.restoreInterruptedJobs(records);
    } catch (_) {
      // Never crash app startup if recovery records cannot be loaded.
    }
  }

  @override
  void dispose() {
    if (_ownsJobController) {
      _jobController.dispose();
    }
    if (_ownsBridge) {
      unawaited(_bridge.dispose());
    }
    super.dispose();
  }

  Map<OperationType, WidgetBuilder> _buildToolRoutes() =>
      <OperationType, WidgetBuilder>{
        OperationType.merge: (_) => MergeScreen(
              jobController: _jobController,
              gatekeeper: _gatekeeper,
              shellClient: _shellClient,
            ),
        OperationType.split: (_) => SplitScreen(
              jobController: _jobController,
              gatekeeper: _gatekeeper,
              shellClient: _shellClient,
            ),
        OperationType.organize: (_) => OrganizeScreen(
              jobController: _jobController,
              gatekeeper: _gatekeeper,
              shellClient: _shellClient,
            ),
        OperationType.imagesToPdf: (routeContext) => ImagesToPdfScreen(
              jobController: _jobController,
              gatekeeper: _gatekeeperEngine,
              shellClient: _shellClient,
              onJobEnqueued: (jobId) => _openProgress(routeContext, jobId),
            ),
        OperationType.pdfToImages: (routeContext) => PdfToImagesScreen(
              jobController: _jobController,
              gatekeeper: _gatekeeperEngine,
              shellClient: _shellClient,
              onJobEnqueued: (jobId) => _openProgress(routeContext, jobId),
            ),
        OperationType.compress: (routeContext) => CompressScreen(
              jobController: _jobController,
              gatekeeper: _gatekeeperEngine,
              shellClient: _shellClient,
              onJobEnqueued: (jobId) => _openProgress(routeContext, jobId),
            ),
      };

  void _openProgress(BuildContext routeContext, String jobId) {
    unawaited(
      Navigator.of(routeContext).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => JobProgressScreen(
            jobId: jobId,
            jobController: _jobController,
            shellClient: _shellClient,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: HomeScreen(
        jobController: _jobController,
        shellClient: _shellClient,
        toolBuilders: _buildToolRoutes(),
      ),
    );
  }
}
