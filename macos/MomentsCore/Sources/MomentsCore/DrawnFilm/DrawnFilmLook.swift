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
    - 每段有自己的取景：人在哪里、手上在做什么、镜头远近，和上一段比至少变一样。不要让两个人从头到尾站在同一个位置，只换小东西和字。
    - 他们手上做的事要一眼看得见：东西画在手边，画得够大，手真的碰到它。屋里做的事，桌子挡在人的前面，东西放在桌上，不要掉在地上。
    - 接缝：前一段最后一刻的画面，和后一段第一刻的画面，必须几乎一样。把两段都要画的东西写成 cast 里的函数，两段用同样的参数调用。
    - 节奏：有动有停。一个动作做完，停半秒到一秒，让人看清表情，再开始下一个。停的时候人还在呼吸、眨眼，头发和衣角慢慢静下来，不是冻住。镜头也一样：跟着人走，到了就停，不要从头到尾一直滑。每 2 到 3 秒有一样新东西就够。
    - 动作要流畅，每一刻都连着变，不要做成一格一格地跳。
    - 人要像真人在动，不像果冻：
      - 头、脸、身体从头到尾宽高比不变。不许压扁、拉长，不许对人物用两个方向不同的缩放。
      - 动作到位就停，不冲过头，不弹回来。出现东西用 out，移动用 io。
      - 动作靠关节和重心：身子绕臀部转，手臂绕肩和肘，腿绕髋和膝。跳起落地就屈膝、停住。摔倒是臀部先着地，身子再倒，手撑住，再起来。
      - 幅度要看得见，但不夸张（身高 224 的人，跟着人的缩放变）：跑步大腿前后 0.67 弧度、手臂 0.77、身子起伏 6；跳起头上下 7 到 15；举手手升高约 80，手肘弯着朝上，两臂不平举；摔倒身子倒 1.0 弧度，头落下约 100；站着只有呼吸，前后不到 0.01 弧度。走多远照故事需要。
      - 快慢：摔下去约 0.09 秒，躺住约 0.1 秒，起来约 0.13 秒，重要的一次多停一会儿；举手 0.3 到 0.4 秒；起步和停步慢慢过渡，不要突然换姿势。
    - 内容来自他们写的话。不要编没写过的事，也不要把照片和话连起来编情节。画面上的字用原话（可以截短，不改字），哪句话说的是哪件事，就配那件事的画面，一次最多一句，每句停留最少 1.6 秒，不挡脸，不压在花的背景上，字号 34 以上，离边 40 以上。
    - 片名和日期要出现。最后让最少 3 张真照片出现（不够 3 张就全部用上），也要从画面里长出来，看清楚最少 2 秒。中间也可以用照片。
    - 这一部的照片这样出场：{照片办法}。不要「照片在上面排一排、人坐在下面」的结尾。
    - 两个主角是卡通人物，每段长得一样，按照片里的特征画（发型、眼镜、衣服颜色）。圆润可爱靠五官和轮廓：头连头发约占身高 36%；眼睛是小黑椭圆加一点高光，脸颊有一点红，手脚用粗圆线，不画手指。角色在画面里要够大，主要镜头身高 200 以上。
    - 表情：平时是浅浅的笑，整部只在关键的一两处大变（张嘴笑、惊讶、眯眼笑），眯眼笑只给高潮。嘴张开多少连着变。会跑、会坐、会回头。
    - 画面要安静、清楚：一眼就看得出谁在做什么。同一时刻只突出一样：动作大的时候脸、背景和字都少动，停下来才让人看表情。背景里的东西少动、慢动，颜色比人物淡一点。有前景、中景、远景，但不要塞满小东西，也不要大片空白。天和地画到画面外面去：镜头推近、拉远，或者整个景缩进窗户、镜片里，四边都不能露底。颜色统一，每段有自己的光线。
    - 描边、纸的纹理和线条的轻轻抖动，都由播放的程序加在每个形状上，你不要自己画：不要给形状再描一圈轮廓，不要画纸纹、噪点，也不要让东西随机抖。你只管把形状画得圆润、干净，叠得清楚。五官、发丝、衣服上的线照常用 line 画。
    """

    /// The two people of the film the owner chose (2026-12-23): joints turn,
    /// nothing is squashed. The AI copies them and changes hair, clothes and colours.
    static let figure = """
    ## 人物照这个画
    两个主角把下面的代码抄进 cast。骨架、比例和关节不要改，只按照片换颜色、发型、眼镜、围巾和衣服。示范里的眼镜、长发和围巾只是例子：照片里没有的，把从「可去掉」到「去到这里」的那几行删掉；照片里有的（马尾、帽子、胡子、围裙）照着加上。外套那一笔就是身子，一定留着，换成照片里的衣服时只改颜色、门襟和扣子；头和外套的轮廓写死，不要让风改它们的宽高。常量名别和自己的重复。要新姿势就给 arms、legs、tilt、down、knee 别的值，或者照同样的办法加参数。

    ```
    const A = { id: 'A', hair: '#26242c', coat: '#2c4a78', dark: '#213a60', leg: '#3b3f4c', boot: '#24252e', hand: '#f3c9a6' };
    const B = { id: 'B', hair: '#7a4a2e', coat: '#ecdcba', dark: '#d3bf97', leg: '#7d5a4a', boot: '#573a2c', hand: '#d13f34' };
    const SKIN = '#f8d3b2', RED = '#d13f34', INK = '#26304a', F = { flat: 1 }, PI = Math.PI;
    // 动作幅度，已经调好，不要改
    const AMT = .7;
    const BEND = .25 + (1 - AMT) * 2.6;
    // 跳：离地多少，落地屈膝多少
    const jump = ph => { const q = -Math.cos(ph); return [Math.max(0, q), Math.max(0, -q) * .42 * Math.sqrt(AMT)]; };
    const drop = k => 59 * (1 - Math.cos(k));
    // 脚底在 (x, y)，身高约 224*s，d 朝向 1 或 -1
    const HEAD = .88;
    function person(x, y, s, w, p) {
      const isA = w === A, d = p.d || 1, run = p.run || 0, go = p.go || 0, down = p.down || 0, wind = p.wind || 0;
      const slow = Math.sin(NOW * 1.7 + (isA ? 0 : 1.6)), knee = p.knee || 0, hipY = lerp(-64 + drop(knee) - Math.abs(Math.sin(run)) * 9 * AMT * go, -22, down), lean = (p.tilt || 0) + .1 * AMT * d * go + slow * .012 * AMT * (1 - go);
      const up = p.up || 0, open = p.mouth || 0, arms = p.arms || [[0, .2], [0, .2]], aw = p.arms ? (p.aw === undefined ? 1 : p.aw) : 0;
      const legs = p.legs || [[1.22, -.06], [1.42, -.06]];
      const upper = f => at(0, hipY, 1, lean, f);
      const arm = i => {
        const k = i ? 1 : -1, S = [21 * k * d, -61]; let a = lerp(.16 * k + slow * .05 * AMT, -Math.sin(run) * 1.1 * AMT * k, go), b = lerp(.2 * k, 1.1 * AMT, go);
        a = lerp(a, arms[i][0] * AMT, aw); b = lerp(b, arms[i][1] * AMT, aw);
        const E = [S[0] + 30 * d * Math.sin(a), S[1] + 30 * Math.cos(a)], H = [E[0] + 28 * d * Math.sin(a + b), E[1] + 28 * Math.cos(a + b)];
        circ(H[0], H[1], isA ? 9.5 : 11, w.hand);
        line(g => { g.moveTo(S[0], S[1]); g.quadraticCurveTo(E[0], E[1], H[0] * .9 + E[0] * .1, H[1] * .9 + E[1] * .1); }, i ? w.coat : w.dark, 19);
      };
      const head = f => at(0, -72, HEAD, -lean * lerp(.6, .1, down) + (p.nod || 0), f), hh = -43;
      at(x, y, s, 0, () => {
        upper(() => {
          // 可去掉：B 的长发
          if (!isA) head(() => paint(g => {
            const q = (wind * 30 + slow * 3 - 18 * d * go) * AMT;
            g.moveTo(-45, hh - 6); g.quadraticCurveTo(-46, hh - 48, 0, hh - 49); g.quadraticCurveTo(46, hh - 48, 45, hh - 6);
            g.quadraticCurveTo(50 + q * .3, hh + 34, 38 + q, hh + 72); g.quadraticCurveTo(q, hh + 82, -38 + q, hh + 72); g.quadraticCurveTo(-50 + q * .3, hh + 34, -45, hh - 6); g.closePath();
          }, w.hair));
          // 去到这里
          arm(0);
        });
        [-1, 1].forEach(k => {
          const a = lerp(lerp(k * .05, Math.sin(run) * k * .95 * AMT, go) + knee, legs[k < 0 ? 0 : 1][0], down), b = lerp(Math.max(0, Math.cos(run) * k) * 1.3 * AMT * go + knee * 2, legs[k < 0 ? 0 : 1][1], down);
          const h = [k * 11 * lerp(1, .5, down), hipY], K = [h[0] + 30 * d * Math.sin(a), h[1] + 30 * Math.cos(a)], L = [K[0] + 29 * d * Math.sin(a - b), Math.min(-5, K[1] + 29 * Math.cos(a - b))];
          line(g => { g.moveTo(h[0], h[1]); g.lineTo(K[0], K[1]); g.lineTo(L[0], L[1]); }, w.leg, 18);
          at(L[0], L[1], 1, -d * 1.15 * down * (p.face || 1), () => oval(5 * d, 0, 15, 9, w.boot));
        });
        upper(() => {
          paint(g => { g.moveTo(-20, -77); g.lineTo(20, -77); g.quadraticCurveTo(31, -68, 34, 10); g.quadraticCurveTo(0, 18, -34, 10); g.quadraticCurveTo(-31, -68, -20, -77); g.closePath(); }, w.coat);
          line(g => { g.moveTo(0, -68); g.lineTo(0, 10); }, w.dark, 3);
          [-48, -28, -8].forEach(v => circ(7, v, 3, isA ? '#c9d6e8' : '#9a7448', F));
          head(() => {
            const fx = (p.look === undefined ? d * .7 : p.look) * 10, lift = up * 6, ey = hh + 2 - lift;
            if (isA) circ(0, hh - 4, 45, w.hair);
            circ(0, hh, 41, SKIN);
            [-27, 27].forEach(k => circ(fx + k, hh + 15 - lift, 7.5, '#f3a896', F));
            const c = (NOW + (isA ? .4 : 1.3)) % 3.4, shut = p.happy ? 1 : c < .14 ? 1 : 0;
            [-15, 15].forEach(k => { const e = fx + k; if (shut) line(g => p.happy ? g.arc(e, ey + 3, 6, PI * 1.12, PI * 1.88) : (g.moveTo(e - 5.5, ey + 2), g.lineTo(e + 5.5, ey + 2)), '#26242c', 3.5); else { oval(e, ey, 5.8, 7.8, '#26242c', F); circ(e + 2, ey - 3, 2.4, '#ffffff', F); } });
            const my = hh + 19 - lift;
            if (open < .12) line(g => g.arc(fx, my - 6, 9, .35, PI - .35), '#8a3b34', 3);
            else { const o = open * 13, W2 = lerp(8, 10.5, open); paint(g => { g.moveTo(fx - W2, my - 2); g.quadraticCurveTo(fx, my, fx + W2, my - 2); g.quadraticCurveTo(fx + 8, my + o, fx, my + o); g.quadraticCurveTo(fx - 8, my + o, fx - W2, my - 2); }, '#8e2f2f', F); }
            if (isA) {
              paint(g => { g.moveTo(-43, hh - 2); g.quadraticCurveTo(-46, hh - 50, 0, hh - 50); g.quadraticCurveTo(46, hh - 50, 43, hh - 2);
                g.lineTo(34, hh - 20); g.lineTo(fx + 16, hh - 13); g.lineTo(fx + 5, hh - 22); g.lineTo(fx - 9, hh - 13); g.lineTo(fx - 18, hh - 21); g.lineTo(-35, hh - 17); g.closePath(); }, w.hair, F);
              // 可去掉：A 的眼镜
              [-15, 15].forEach(k => line(g => g.arc(fx + k, ey, 12.5, 0, 7), '#4a4f5e', 3));
              line(g => { g.moveTo(fx - 3, ey); g.lineTo(fx + 3, ey); }, '#4a4f5e', 3);
              // 去到这里
            } else paint(g => { g.moveTo(-44, hh + 8); g.quadraticCurveTo(-48, hh - 49, 0, hh - 49); g.quadraticCurveTo(48, hh - 49, 44, hh + 8);
              g.quadraticCurveTo(36, hh - 12, fx + 8, hh - 27); g.quadraticCurveTo(fx - 10, hh - 10, -36, hh - 8); g.closePath(); }, w.hair, F);
          });
          // 可去掉：B 的围巾
          if (!isA) {
            const q = (wind * 60 - 58 * d * go) * AMT + 7, z = slow * 6 * AMT;
            paint(g => { g.moveTo(-8, -76); g.lineTo(10, -76); g.quadraticCurveTo(q * .5 + 8, -54 + z, q + 9, -24 - Math.abs(q) * .6 - z); g.lineTo(q - 9, -20 - Math.abs(q) * .45 - z); g.quadraticCurveTo(q * .4 - 8, -44 + z, -8, -76); g.closePath(); }, '#b8332b');
            rr(-27, -85, 54, 20, 10, RED);
          }
          // 去到这里
          arm(1);
        });
      });
    }
    ```

    用法（s 是人的缩放，位移也要乘 s）：
    - 站：person(x, y, s, A, {})；跑：{ run: t * 11, go: 1 }，起步停步时 go 在 0 和 1 之间慢慢变
    - 举手：{ arms: [[-2.15, -BEND], [2.15, BEND]], aw: k }，k 从 0 到 1；arms 是两只手臂的 [肩, 肘] 角度，0 朝下，会再乘 AMT，所以要先把真实角度除以 0.7；legs 和 tilt 就是真实角度；aw 是用它几成
    - 跳：const [air, give] = jump(t * 14); person(x, y - air * 7 * s, s, A, { knee: give })
    - 往后坐倒，f 从 0 到 1：person(x - 36 * f * s, y, s, A, { down: f, tilt: -1.02 * f, arms: [[2.2, .4], [2.6, .3]], aw: f, legs: [[1.3, -.05], [1.88, .35]] })；往前扑倒：x 加，tilt 取正，再加 face: -1, legs: [[-1.35, .1], [-1.4, .53]]。这是朝右的写法，d 为 -1 时 x 的位移和 tilt 都反号
    - 坐在地上：{ down: 1 }；笑：mouth 从 0 到 1；眯眼：happy: true；看哪边：look 从 -1 到 1；抬头：up 从 0 到 1；风：wind 从 0 到 1，只吹头发和围巾
    """
}
