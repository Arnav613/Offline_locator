import 'package:flutter/material.dart';

import 'live_tab.dart';
import 'synthetic_tab.dart';

/// Developer screen.
///
/// Two tabs, and the split is the point. **Live** runs the engine against real
/// sensors and records the session; **Synthetic** runs the same engine against a
/// generated walk with a known answer. Anything that behaves differently between
/// them is a fault in the native layer rather than in the estimator, which is
/// otherwise a genuinely hard thing to tell apart on a dancefloor at 2am.
class DebugScreen extends StatelessWidget {
  const DebugScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Engine debug'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Live', icon: Icon(Icons.sensors)),
              Tab(text: 'Synthetic', icon: Icon(Icons.timeline)),
            ],
          ),
        ),
        body: const TabBarView(
          children: [
            LiveTab(),
            SyntheticTab(),
          ],
        ),
      ),
    );
  }
}
