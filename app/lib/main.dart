import 'package:flutter/material.dart';

void main() {
  runApp(const OfflinePdfToolboxPocApp());
}

class OfflinePdfToolboxPocApp extends StatelessWidget {
  const OfflinePdfToolboxPocApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Offline PDF Toolbox POC',
      theme: ThemeData.light(useMaterial3: true),
      darkTheme: ThemeData.dark(useMaterial3: true),
      home: const Scaffold(
        body: Center(
          child: Text('Offline PDF Toolbox — Wave-1 POC'),
        ),
      ),
    );
  }
}
