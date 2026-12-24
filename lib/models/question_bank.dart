class QuestionBank {
  final int? id;
  final String name;
  final String? fileSource;
  final int questionCount;
  final String createdAt;
  final String? subject; // F3b 学科标签，用于 AI 讲解口吻调整

  QuestionBank({
    this.id,
    required this.name,
    this.fileSource,
    this.questionCount = 0,
    required this.createdAt,
    this.subject,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'file_source': fileSource,
      'question_count': questionCount,
      'created_at': createdAt,
      'subject': subject,
    };
  }

  factory QuestionBank.fromMap(Map<String, dynamic> map) {
    return QuestionBank(
      id: map['id'] as int?,
      name: map['name'] as String,
      fileSource: map['file_source'] as String?,
      questionCount: map['question_count'] as int? ?? 0,
      createdAt: map['created_at'] as String,
      subject: map['subject'] as String?,
    );
  }

  QuestionBank copyWith({
    int? id,
    String? name,
    String? fileSource,
    int? questionCount,
    String? createdAt,
    String? subject,
  }) {
    return QuestionBank(
      id: id ?? this.id,
      name: name ?? this.name,
      fileSource: fileSource ?? this.fileSource,
      questionCount: questionCount ?? this.questionCount,
      createdAt: createdAt ?? this.createdAt,
      subject: subject ?? this.subject,
    );
  }
}
