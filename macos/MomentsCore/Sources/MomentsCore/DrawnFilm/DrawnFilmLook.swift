// not-high-risk: sentences about how a drawn film should look; keeps and sends nothing itself
/// Everything the AI is told about how a film should look and move, in one
/// place: the tale, the figures, the pace, the light. How code is handed in,
/// and what may be sent, is in `DrawnFilmBrief`; line, texture and colour of a
/// style are put on by the page (`draw` in `DrawnFilmCanvas`).
enum DrawnFilmLook {
    /// Left to itself the AI ends every film with the photos in a row, so the
    /// app picks the way, the one used least lately. Nothing of another
    /// chapter has to be told for that.
    static let photoWays = [
        "照片从一样正在飘落或飞起的东西里翻过来变成，一张一张被镜头追上",
        "主角手里或身边的东西打开，照片从里面一张接一张升起来，镜头推近每一张",
        "镜头沿着一条路、一条线或一条河往前走，照片立在路边，走到哪张看清哪张",
        "画面里的窗、门、镜子或屏幕一格格亮起来，每一格变成一张照片",
        "照片一张叠一张落在桌面或地面上，每落一张都把下面那张推开一点",
        "主角把照片一张张贴、挂或夹到画面里的东西上，镜头跟着手走",
    ]

    static let rules = """
    ## 要什么
    - 总长 20 到 26 秒，6 到 9 段。横屏 960 x 540。
    - 流动：下一段要从上一段的画面里长出来。东西变成东西（形状相近的两样互相变），或者镜头跟着一样东西走进下一个地方。不许黑场、淡入淡出、整屏推移、硬切。每部最少有三处「变形」式的转场，要让人看得懂是什么变成了什么。
    - 接缝：前一段最后一刻的画面，和后一段第一刻的画面，必须几乎一样。把两段都要画的东西写成 cast 里的函数，两段用同样的参数调用。
    - 节奏：每 1 到 2 秒有一样新东西。不要让人站着不动超过 1 秒。镜头也在动。
    - 内容来自他们写的话。不要编没写过的事，也不要把照片和话连起来编情节。画面上的字用原话（可以截短，不改字），一次最多一句，每句停留最少 1.6 秒，不挡脸，不压在花的背景上，字号 34 以上，离边 40 以上。
    - 片名和日期要出现。最后让最少 3 张真照片出现（不够 3 张就全部用上），也要从画面里长出来，看清楚最少 2 秒。中间也可以用照片。
    - 这一部的照片这样出场：{照片办法}。不要「照片在上面排一排、人坐在下面」的结尾。
    - 两个主角是卡通人物，每段长得一样，按照片里的特征画：头大约占身高三分之一，圆脸，眼睛有神，手脚用粗圆线，会跑、会坐、会回头、有表情，衣服头发跟着动作摆。角色在画面里要够大，主要镜头身高 200 以上。
    - 画面要满：有前景、中景、远景，颜色统一，每段有自己的光线。不要大片空白。
    """
}
