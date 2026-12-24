/// 题库分组（v13 起）。
///
/// 设计口径（与用户确认）：分组是**标签**，不是文件夹——一个题库可以同时属于
/// 多个分组；「未分组」不是一个真实分组，而是「没有任何关联行」的题库。
/// 因此删除分组只删标签，组内题库自动回到未分组，题目与作答记录一律不动。
class BankGroup {
  /// 「未分组」在筛选器里的伪 id（不入库，只用于 UI 选中态）。
  static const int ungroupedId = -1;

  final int? id;
  final String name;

  /// 显示顺序，1 起；0 表示新建时未指定（insert 时追加到末尾）。
  final int sortOrder;
  final String createdAt;

  /// 同步标识（与题库/题目同一套 uid 口径，跨设备合并用）。
  final String? uid;
  final String? updatedAt;

  BankGroup({
    this.id,
    required this.name,
    this.sortOrder = 0,
    required this.createdAt,
    this.uid,
    this.updatedAt,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'sort_order': sortOrder,
      'created_at': createdAt,
      'uid': uid,
      'updated_at': updatedAt,
    };
  }

  factory BankGroup.fromMap(Map<String, dynamic> map) {
    return BankGroup(
      id: map['id'] as int?,
      name: map['name'] as String,
      sortOrder: map['sort_order'] as int? ?? 0,
      createdAt: map['created_at'] as String,
      uid: map['uid'] as String?,
      updatedAt: map['updated_at'] as String?,
    );
  }

  BankGroup copyWith({
    int? id,
    String? name,
    int? sortOrder,
    String? createdAt,
    String? uid,
    String? updatedAt,
  }) {
    return BankGroup(
      id: id ?? this.id,
      name: name ?? this.name,
      sortOrder: sortOrder ?? this.sortOrder,
      createdAt: createdAt ?? this.createdAt,
      uid: uid ?? this.uid,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
