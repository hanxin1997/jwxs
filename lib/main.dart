import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as mobile;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'editor.dart';
import 'sql_workspace.dart';
import 'workspace.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(NovelApp(openWorkspace: openLocalWorkspace));
}

Future<Workspace> openLocalWorkspace() async {
  final directory = await getApplicationSupportDirectory();
  await directory.create(recursive: true);
  final schema = await rootBundle.loadString('assets/sql/workspace_v1.sql');
  final factory = switch (Platform.operatingSystem) {
    'android' || 'ios' || 'macos' => mobile.databaseFactory,
    _ => databaseFactoryFfi,
  };
  if (factory == databaseFactoryFfi) sqfliteFfiInit();
  return SqlWorkspace.open(factory, path.join(directory.path, 'workspace.sqlite'), schema);
}

class NovelApp extends StatefulWidget {
  const NovelApp({super.key, required this.openWorkspace});
  final Future<Workspace> Function() openWorkspace;

  @override
  State<NovelApp> createState() => _NovelAppState();
}

class _NovelAppState extends State<NovelApp> {
  late Future<Workspace> _opening = widget.openWorkspace();

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '章间',
    debugShowCheckedModeBanner: false,
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff315d4b)),
      scaffoldBackgroundColor: const Color(0xfff8f7f1),
      inputDecorationTheme: const InputDecorationTheme(border: OutlineInputBorder()),
    ),
    home: FutureBuilder<Workspace>(
      future: _opening,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Scaffold(body: Center(child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('无法打开本地工作区，原有文件未被重置。'),
              TextButton(
                onPressed: () => setState(() => _opening = widget.openWorkspace()),
                child: const Text('重试'),
              ),
            ],
          )));
        }
        if (!snapshot.hasData) {
          return const Scaffold(body: Center(child: CircularProgressIndicator()));
        }
        return Editor(workspace: snapshot.data!);
      },
    ),
  );
}
