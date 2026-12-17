/// 应用入口。
///
/// 装配 ProviderScope 并启动根 Widget。
/// 技术风险集中在网络层（TLS 证书、SSE 解析、错误分类、max_tokens 陷阱），
/// 因此诊断页提供了独立的连通性自检入口。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProviderScope(child: AiRoundtableApp()));
}
