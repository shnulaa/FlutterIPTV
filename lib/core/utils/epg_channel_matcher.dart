/// Channel name normalization and alias matching helper for EPG lookup.
///
/// Designed for Chinese / HK / TW / international IPTV playlists and XMLTV
/// feeds (e.g. erw, zsdc, 51zmt, 112114).
class EpgChannelMatcher {
  EpgChannelMatcher._();

  static final RegExp _pureNumericRegex = RegExp(r'^\d+$');

  /// Bracketed noise tags that carry stream/quality/ISP metadata rather than
  /// channel identity (e.g. `[1080P]`, `(高清)`, `【50FPS】`, `(测试)`).
  static final RegExp _noiseBracketRegex = RegExp(
    r'[\(\[（【《]\s*(?:'
    r'超高清|高清|超清|蓝光|原画|标清|普清|高码率|低码率|高码|低码|流畅|极速|'
    r'测试|备用|备选|专线|官源|直连|卡顿|画质|免费|会员|'
    r'电信|联通|移动|广电|组播|单播|内网|外网|代理|'
    r'IPTV|IPV[46]|HD|FHD|UHD|SD|BD|4K|8K|HDR(?:10\+?)?|HLG|SDR|DOLBY|ATMOS|'
    r'H\.?26[45]|HEVC|AVC|1080[PI]?|720[PI]?|576[PI]?|480[PI]?|2160[PI]?|4320[PI]?|'
    r'\d+\s*FPS|\d+\s*P|\d+\s*M|VIP|'
    r'[\d\s/\-+|.,]*(?:FPS|P|K|M|HD|FHD|UHD|SDR|HDR|HEVC|H\.?26[45]|IPV[46]|高清|超清|超高清|蓝光|标清|测试|备用)'
    r'[^)\]}）】》]*'
    r')\s*[\)\]）】》]',
    caseSensitive: false,
  );

  static final RegExp _anyBracketRegex = RegExp(r'[\(\[（【《][^)\]）】》]*[\)\]）】》]');

  /// Whitespace-separated technical tags stripped before removing spaces so
  /// tags like `HBO HD` or `SDTV HD` don't merge into the channel core.
  static final RegExp _spacedTechTagRegex = RegExp(
    r'(?:^|[\s\-_|/·•・])+('
    r'1080[PI]?|720[PI]?|576[PI]?|480[PI]?|2160[PI]?|4320[PI]?|'
    r'\d+FPS|H\.?26[45]|HEVC|AVC|HDR(?:10\+?)?|HLG|SDR|DOLBY|ATMOS|'
    r'IPV[46]|FHD|UHD|HD|SD|BD|VIP'
    r')(?=$|[\s\-_|/·•・])',
    caseSensitive: false,
  );

  /// Attached technical tags (no space) with letter boundaries so `SDTV` is
  /// never corrupted while `CCTV1HD`, `CCTV5+HD`, `湖南卫视HD` are cleaned.
  static final RegExp _attachedTechTagRegex = RegExp(
    r'(?<![A-Z0-9])(?:1080[PI]?|720[PI]?|576[PI]?|480[PI]?|2160[PI]?|4320[PI]?|\d+FPS|H\.?26[45]|HEVC|AVC|HDR(?:10\+?)?|HLG|SDR|IPV[46])(?![A-Z])|'
    r'(?<![A-Z])(?:FHD|UHD|HD|SD)(?![A-Z])',
  );

  static final RegExp _trailingNoiseZhRegex = RegExp(
    r'(?:超高清|超清|高清|蓝光|原画|标清|普清|高码率|低码率|高码|低码|流畅|极速|测试|备用|备选|专线|官源|直连|电信源|联通源|移动源|广电源|组播|单播)+$',
  );

  static final RegExp _separatorRegex = RegExp(r'[-\s_·•・./|:：]+');

  static final RegExp _cctvZhPrefixRegex = RegExp(
    r'^(?:中央|央视|CCTV)(十[一二三四五六七]?|[一二三四五六七八九十]|\d+)(\+|PLUS|加)?(?:套|台|频道)?',
  );

  static final RegExp _cetvZhPrefixRegex = RegExp(
    r'^(?:中国教育(?:电视台)?|CETV)0*([1-4一二三四])(?:套|台|频道)?',
  );

  static final RegExp _cctvLeadingZeroRegex = RegExp(r'CCTV0*(\d+)');
  static final RegExp _cetvLeadingZeroRegex = RegExp(r'CETV0*(\d+)');
  static final RegExp _cctv5PlusRegex = RegExp(r'CCTV5(?:PLUS|加)');
  static final RegExp _cctvTrailingZhRegex =
      RegExp(r'^(CCTV\d+\+?)[\u4e00-\u9fa5]+$');
  static final RegExp _cetvTrailingZhRegex =
      RegExp(r'^(CETV\d+)[\u4e00-\u9fa5]+$');

  static final RegExp _trailingStationSuffixRegex =
      RegExp(r'(?:电视台|电视|综合频道|频道|台)$');
  static final RegExp _brandPrefixRegex =
      RegExp(r'^(?:NEWTV|SITV|BESTV|IHOT|IPTV|华数|咪咕|百视通|天翼)(.+)$');
  static final RegExp _cctvSpecialtyZhRegex =
      RegExp(r'^CCTV([\u4e00-\u9fa5]{2,})$');
  static final RegExp _brtvPrefixRegex = RegExp(r'^BR?TV(.+)$');
  static final RegExp _weishiPrefixRegex = RegExp(r'^(.+?卫视).+$');

  static const Map<String, String> _zhNumToArabic = {
    '一': '1',
    '二': '2',
    '三': '3',
    '四': '4',
    '五': '5',
    '六': '6',
    '七': '7',
    '八': '8',
    '九': '9',
    '十': '10',
    '十一': '11',
    '十二': '12',
    '十三': '13',
    '十四': '14',
    '十五': '15',
    '十六': '16',
    '十七': '17',
  };

  /// Common Traditional -> Simplified characters that frequently appear in
  /// Chinese / HK / TW IPTV channel names.
  static const Map<String, String> _tradToSimp = {
    '衛': '卫',
    '視': '视',
    '臺': '台',
    '鳳': '凤',
    '資': '资',
    '訊': '讯',
    '綜': '综',
    '財': '财',
    '經': '经',
    '體': '体',
    '電': '电',
    '劇': '剧',
    '紀': '纪',
    '錄': '录',
    '戲': '戏',
    '藝': '艺',
    '樂': '乐',
    '娛': '娱',
    '廣': '广',
    '東': '东',
    '華': '华',
    '國': '国',
    '際': '际',
    '聞': '闻',
    '軍': '军',
    '農': '农',
    '業': '业',
    '兒': '儿',
    '語': '语',
    '歐': '欧',
    '灣': '湾',
    '區': '区',
    '頻': '频',
    '濟': '济',
    '緯': '纬',
    '來': '来',
    '無': '无',
    '線': '线',
    '黃': '黄',
    '粵': '粤',
    '漢': '汉',
    '蘇': '苏',
    '遼': '辽',
    '寧': '宁',
    '陝': '陕',
    '貴': '贵',
    '雲': '云',
    '內': '内',
    '龍': '龙',
    '廈': '厦',
    '門': '门',
    '慶': '庆',
    '肅': '肃',
    '連': '连',
    '濱': '滨',
    '滬': '沪',
    '閩': '闽',
    '贛': '赣',
    '魯': '鲁',
    '瓊': '琼',
    '晉': '晋',
    '蘭': '兰',
    '瀋': '沈',
    '鄭': '郑',
    '揚': '扬',
    '紹': '绍',
    '興': '兴',
    '溫': '温',
    '蕪': '芜',
    '島': '岛',
    '煙': '烟',
    '濰': '潍',
    '陽': '阳',
    '長': '长',
    '頭': '头',
    '亞': '亚',
    '薩': '萨',
    '銀': '银',
    '烏': '乌',
    '齊': '齐',
    '歷': '历',
    '懸': '悬',
    '動': '动',
    '畫': '画',
    '競': '竞',
    '賽': '赛',
    '節': '节',
    '導': '导',
    '講': '讲',
    '壇': '坛',
    '養': '养',
    '寶': '宝',
    '庫': '库',
    '釣': '钓',
    '魚': '鱼',
    '圍': '围',
    '網': '网',
    '時': '时',
    '舊': '旧',
    '場': '场',
    '風': '风',
    '擊': '击',
    '總': '总',
    '標': '标',
    '藍': '蓝',
    '碼': '码',
    '專': '专',
    '備': '备',
    '測': '测',
    '試': '试',
    '號': '号',
    '愛': '爱',
    '優': '优',
    '點': '点',
    '開': '开',
    '關': '关',
    '實': '实',
    '報': '报',
    '書': '书',
    '學': '学',
    '聯': '联',
    '鐵': '铁',
    '萬': '万',
    '眾': '众',
    '發': '发',
    '現': '现',
    '環': '环',
    '觀': '观',
    '雙': '双',
    '雜': '杂',
    '飛': '飞',
    '車': '车',
    '機': '机',
    '設': '设',
    '計': '计',
    '論': '论',
    '評': '评',
    '證': '证',
    '說': '说',
    '讀': '读',
    '課': '课',
    '調': '调',
    '談': '谈',
    '識': '识',
    '醫': '医',
    '藥': '药',
    '館': '馆',
    '園': '园',
    '圖': '图',
    '團': '团',
    '歡': '欢',
    '熱': '热',
    '檔': '档',
    '強': '强',
    '獻': '献',
    '創': '创',
    '驚': '惊',
    '諜': '谍',
    '戰': '战',
    '鄉': '乡',
    '婦': '妇',
    '邊': '边',
    '隴': '陇',
    '嶺': '岭',
    '滿': '满',
    '維': '维',
    '爾': '尔',
  };

  /// Unambiguous canonical aliases (after strict normalization).
  static const Map<String, String> _canonicalAliases = {
    // CCTV Chinese names without number
    'CCTV综合': 'CCTV1',
    'CCTV财经': 'CCTV2',
    'CCTV综艺': 'CCTV3',
    'CCTV中文国际': 'CCTV4',
    'CCTV体育': 'CCTV5',
    'CCTV体育赛事': 'CCTV5+',
    'CCTV电影': 'CCTV6',
    'CCTV国防军事': 'CCTV7',
    'CCTV军事农业': 'CCTV7',
    'CCTV电视剧': 'CCTV8',
    'CCTV纪录': 'CCTV9',
    'CCTV记录': 'CCTV9',
    'CCTV科教': 'CCTV10',
    'CCTV戏曲': 'CCTV11',
    'CCTV社会与法': 'CCTV12',
    'CCTV新闻': 'CCTV13',
    'CCTV少儿': 'CCTV14',
    'CCTV音乐': 'CCTV15',
    'CCTV奥林匹克': 'CCTV16',
    'CCTV农业农村': 'CCTV17',
    'CCTV4欧': 'CCTV4欧洲',
    'CCTV4欧洲版': 'CCTV4欧洲',
    'CCTV4美': 'CCTV4美洲',
    'CCTV4美洲版': 'CCTV4美洲',
    'CCTV4亚': 'CCTV4',
    'CCTV4亚洲': 'CCTV4',
    'CCTV4亚洲版': 'CCTV4',

    // CGTN
    'CGTN英语': 'CGTN',
    'CGTN英文': 'CGTN',
    'CGTN新闻': 'CGTN',
    'CGTN国际': 'CGTN',
    'CGTN西班牙语': 'CGTN西语',
    'CGTN阿拉伯语': 'CGTN阿语',
    'CGTN俄罗斯语': 'CGTN俄语',
    'CGTN俄语国际': 'CGTN俄语',
    'CGTN法语国际': 'CGTN法语',
    'CGTN西语国际': 'CGTN西语',
    'CGTN阿语国际': 'CGTN阿语',
    'CGTN纪录片': 'CGTN纪录',
    'CGTN记录': 'CGTN纪录',
    'CGTN英文纪录': 'CGTN纪录',
    'CGTNDOC': 'CGTN纪录',
    'CGTNDOCUMENTARY': 'CGTN纪录',

    // Phoenix TV
    '凤凰卫视中文台': '凤凰中文',
    '凤凰卫视中文': '凤凰中文',
    '凤凰中文台': '凤凰中文',
    '凤凰卫视资讯台': '凤凰资讯',
    '凤凰卫视资讯': '凤凰资讯',
    '凤凰资讯台': '凤凰资讯',
    '凤凰卫视香港台': '凤凰香港',
    '凤凰卫视香港': '凤凰香港',
    '凤凰香港台': '凤凰香港',

    // Beijing TV (BRTV / BTV)
    'BRTV北京卫视': '北京卫视',
    'BTV北京卫视': '北京卫视',
    'BTV1': '北京卫视',
    'BRTV1': '北京卫视',
    'BRTV文艺': '北京文艺',
    'BTV文艺': '北京文艺',
    'BTV2': '北京文艺',
    'BRTV科教': '北京纪实科教',
    'BTV科教': '北京纪实科教',
    'BRTV纪实科教': '北京纪实科教',
    'BTV纪实科教': '北京纪实科教',
    'BTV3': '北京纪实科教',
    'BRTV影视': '北京影视',
    'BTV影视': '北京影视',
    'BTV4': '北京影视',
    'BRTV财经': '北京财经',
    'BTV财经': '北京财经',
    'BTV5': '北京财经',
    'BRTV体育休闲': '北京体育休闲',
    'BTV体育休闲': '北京体育休闲',
    'BRTV冬奥纪实': '北京体育休闲',
    'BTV冬奥纪实': '北京体育休闲',
    '北京冬奥纪实': '北京体育休闲',
    'BTV6': '北京体育休闲',
    'BRTV生活': '北京生活',
    'BTV生活': '北京生活',
    'BTV7': '北京生活',
    'BRTV新闻': '北京新闻',
    'BTV新闻': '北京新闻',
    'BTV9': '北京新闻',
    'BRTV国际': '北京国际',
    'BTV国际': '北京国际',
    'BRTV卡酷少儿': '卡酷少儿',
    'BTV卡酷少儿': '卡酷少儿',
    '北京卡酷少儿': '卡酷少儿',
    '卡酷动画': '卡酷少儿',

    // Provincial / Rebranded channels
    '南方卫视': '大湾区卫视',
    '广东南方卫视': '大湾区卫视',
    '旅游卫视': '海南卫视',
    '上海东方卫视': '东方卫视',
    '炫动卡通': '哈哈炫动',
    '上海哈哈炫动': '哈哈炫动',
    '湖南金鹰卡通': '金鹰卡通',
    '湖南金鹰纪实': '金鹰纪实',
    '广东嘉佳卡通': '嘉佳卡通',
    '江苏优漫卡通': '优漫卡通',
    '浙江经视': '浙江经济生活',
    '浙江钱江都市': '钱江都市',
    '钱江频道': '钱江都市',
    '广东珠江台': '广东珠江',
    '珠江台': '广东珠江',
    'CHC高清电影': 'CHC影迷电影',
    '上海第一财经': '第一财经',
    '上海五星体育': '五星体育',

    // Hong Kong / Taiwan
    'TVB翡翠台': '翡翠台',
    '无线翡翠台': '翡翠台',
    'TVB明珠台': '明珠台',
    '无线明珠台': '明珠台',
    'TVB新闻台': '无线新闻',
    'TVB无线新闻': '无线新闻',
    '无线新闻台': '无线新闻',
    'TVBJ2': 'TVBPLUS',
    'J2': 'TVBPLUS',
    'TVB黄金翡翠台': '黄金翡翠台',
    'HOYTV': 'HOY77',
    'HOYTV77': 'HOY77',
    '香港开电视': 'HOY77',
    'HOY国际财经台': 'HOY76',
    'HOY资讯台': 'HOY78',
    '港台电视31': 'RTHK31',
    '港台电视32': 'RTHK32',
    '港台电视33': 'RTHK33',
    '港台电视34': 'RTHK34',
    '港台电视35': 'RTHK35',
  };

  /// Secondary cross-aliases checked only when the primary normalized name has
  /// no direct hit in the loaded EPG.
  static const Map<String, List<String>> _fallbackCrossAliases = {
    'CCTVNEWS': ['CGTN'],
    'CGTN': ['CCTVNEWS'],
    'CCTV9': ['CCTV纪录'],
    '凤凰中文': ['凤凰卫视中文台', '凤凰卫视中文'],
    '凤凰资讯': ['凤凰卫视资讯台', '凤凰卫视资讯'],
    '凤凰香港': ['凤凰卫视香港台', '凤凰卫视香港'],
    '大湾区卫视': ['南方卫视'],
    '海南卫视': ['旅游卫视'],
    'CHC影迷电影': ['CHC高清电影'],
    'TVBPLUS': ['J2', 'TVBJ2'],
  };

  /// Returns `true` when [id] is a pure integer string such as `"1"`, `"42"`.
  /// Many XMLTV generators (including `erw.xml.gz`) assign sequential integer
  /// channel IDs that can easily collide with unrelated `tvg-id` numbers in a
  /// user's M3U playlist.
  static bool isPureNumericId(String id) => _pureNumericRegex.hasMatch(id.trim());

  /// Convert full-width ASCII and common Traditional Chinese characters into
  /// half-width uppercase ASCII and Simplified Chinese.
  static String _preprocessChars(String input) {
    final buffer = StringBuffer();
    for (int i = 0; i < input.length; i++) {
      final code = input.codeUnitAt(i);
      if (code == 0x3000) {
        buffer.writeCharCode(0x20);
      } else if (code >= 0xFF01 && code <= 0xFF5E) {
        buffer.writeCharCode(code - 0xFEE0);
      } else {
        final ch = input[i];
        buffer.write(_tradToSimp[ch] ?? ch);
      }
    }
    return buffer.toString().toUpperCase();
  }

  /// Strict normalization preserving meaningful channel variants such as
  /// `CCTV4K`, `CCTV8K`, `CCTV4欧洲`, `CCTV4美洲`, `4K电影`, `大湾区卫视海外版`.
  static String normalizeStrict(String name, {bool stripAllBrackets = false}) {
    var normalized = _preprocessChars(name).trim();
    if (normalized.isEmpty) return '';

    // 1. Strip bracketed metadata (either noise-only or all brackets)
    if (stripAllBrackets) {
      normalized = normalized.replaceAll(_anyBracketRegex, ' ');
    } else {
      normalized = normalized.replaceAll(_noiseBracketRegex, ' ');
      // Remove empty/remaining bracket punctuation while keeping meaningful inner text
      normalized = normalized.replaceAll(RegExp(r'[\(\)\[\]（）【】《》]'), ' ');
    }

    // 2. Strip whitespace-delimited technical tags before collapsing spaces
    normalized = normalized.replaceAll(_spacedTechTagRegex, ' ');

    // 3. Remove separators (preserve '+' for CCTV5+ / CM+)
    normalized = normalized.replaceAll(_separatorRegex, '');
    if (normalized.isEmpty) return '';

    // 4. Normalize Chinese/English CCTV & CETV prefixes
    normalized = normalized.replaceFirstMapped(_cctvZhPrefixRegex, (m) {
      final rawNum = m.group(1)!;
      final numStr = _zhNumToArabic[rawNum] ??
          int.tryParse(rawNum)?.toString() ??
          rawNum;
      final plus = m.group(2) != null ? '+' : '';
      return 'CCTV$numStr$plus';
    });
    normalized = normalized.replaceFirstMapped(_cetvZhPrefixRegex, (m) {
      final rawNum = m.group(1)!;
      final numStr = _zhNumToArabic[rawNum] ?? rawNum;
      return 'CETV$numStr';
    });

    normalized = normalized.replaceAllMapped(
      _cctvLeadingZeroRegex,
      (m) => 'CCTV${m.group(1)}',
    );
    normalized = normalized.replaceAllMapped(
      _cetvLeadingZeroRegex,
      (m) => 'CETV${m.group(1)}',
    );
    normalized = normalized.replaceAll(_cctv5PlusRegex, 'CCTV5+');

    // 5. Strip attached technical tags (HD/FHD/UHD/SD/1080P/50FPS/H265...)
    //    while preserving 4K/8K and protecting SDTV.
    normalized = normalized.replaceAll(_attachedTechTagRegex, '');

    // 6. Strip trailing Chinese quality/source noise
    normalized = normalized.replaceAll(_trailingNoiseZhRegex, '');

    // 7. Apply canonical alias before CCTV Chinese-suffix trimming so names
    //    like `CCTV4欧洲` / `CCTV4美洲` / `CCTV新闻` stay accurate.
    normalized = _canonicalAliases[normalized] ?? normalized;

    // 8. Trim descriptive Chinese suffix on numbered CCTV/CETV channels
    //    (e.g. `CCTV1综合` -> `CCTV1`, `CCTV5+体育赛事` -> `CCTV5+`)
    //    while protecting `CCTV4欧洲` and `CCTV4美洲`.
    if (normalized != 'CCTV4欧洲' && normalized != 'CCTV4美洲') {
      normalized = normalized.replaceFirstMapped(
        _cctvTrailingZhRegex,
        (m) => m.group(1)!,
      );
      normalized = normalized.replaceFirstMapped(
        _cetvTrailingZhRegex,
        (m) => m.group(1)!,
      );
    }

    // Re-check canonical alias after trimming (e.g. `凤凰卫视中文台` after stripping HD)
    normalized = _canonicalAliases[normalized] ?? normalized;

    return normalized;
  }

  /// Build ordered, deduplicated lookup keys for matching a playlist channel
  /// name against EPG's index, from highest precision to relaxed fallbacks.
  static List<String> buildLookupCandidates(String name) {
    final candidates = <String>[];
    void add(String value) {
      if (value.isNotEmpty && !candidates.contains(value)) {
        candidates.add(value);
      }
    }

    final strict = normalizeStrict(name);
    add(strict);

    // Bracket-stripped variant (e.g. `大湾区卫视（海外版）` -> `大湾区卫视`)
    final noBrackets = normalizeStrict(name, stripAllBrackets: true);
    add(noBrackets);

    // Generate relaxed variants from both strict and bracket-stripped bases
    final bases = <String>[
      if (strict.isNotEmpty) strict,
      if (noBrackets.isNotEmpty && noBrackets != strict) noBrackets,
    ];

    for (final base in bases) {
      // Quality-4K/8K-stripped variant (for streams like `CCTV1 4K`, `湖南卫视4K`,
      // `CCTV16奥林匹克4K`) — never collapse dedicated `CCTV4K` / `CCTV8K`.
      if (base != 'CCTV4K' &&
          base != 'CCTV8K' &&
          (base.contains('4K') || base.contains('8K'))) {
        var stripped4k = base.replaceAll(RegExp(r'(?:4K|8K)'), '');
        stripped4k = stripped4k.replaceAll(_trailingNoiseZhRegex, '');
        if (stripped4k != 'CCTV4欧洲' && stripped4k != 'CCTV4美洲') {
          stripped4k = stripped4k.replaceFirstMapped(
            _cctvTrailingZhRegex,
            (m) => m.group(1)!,
          );
        }
        stripped4k = _canonicalAliases[stripped4k] ?? stripped4k;
        if (stripped4k.isNotEmpty && stripped4k != 'CCTV') {
          add(stripped4k);
          final stripped4kNoSuffix = _stripStationSuffix(stripped4k);
          if (stripped4kNoSuffix != null) {
            add(_canonicalAliases[stripped4kNoSuffix] ?? stripped4kNoSuffix);
          }
        }
      }

      // Suffix-stripped variant (`广东珠江频道` -> `广东珠江`, `广东体育台` -> `广东体育`)
      final noSuffix = _stripStationSuffix(base);
      if (noSuffix != null) {
        add(_canonicalAliases[noSuffix] ?? noSuffix);
      }

      // BRTV / BTV -> 北京...
      final brtvMatch = _brtvPrefixRegex.firstMatch(base);
      if (brtvMatch != null) {
        final rest = brtvMatch.group(1)!;
        if (rest.length >= 2) {
          final bj = rest.startsWith('北京') ? rest : '北京$rest';
          add(_canonicalAliases[bj] ?? bj);
          final bjNoSuffix = _stripStationSuffix(bj);
          if (bjNoSuffix != null) add(bjNoSuffix);
        }
      }

      // Brand-prefix-stripped (`NewTV动作电影` -> `动作电影`, `SiTV劲爆体育` -> `劲爆体育`)
      final brandMatch = _brandPrefixRegex.firstMatch(base);
      if (brandMatch != null) {
        final rest = brandMatch.group(1)!;
        if (rest.length >= 2) {
          add(_canonicalAliases[rest] ?? rest);
          final restNoSuffix = _stripStationSuffix(rest);
          if (restNoSuffix != null) add(restNoSuffix);
        }
      }

      // CCTV specialty channels (`CCTV风云足球` -> `风云足球`, `CCTV第一剧场` -> `第一剧场`)
      final cctvSpec = _cctvSpecialtyZhRegex.firstMatch(base);
      if (cctvSpec != null) {
        final rest = cctvSpec.group(1)!;
        if (rest.length >= 2) {
          add(rest);
          final restNoSuffix = _stripStationSuffix(rest);
          if (restNoSuffix != null) add(restNoSuffix);
        }
      }

      // Provincial satellite TV trailing text (`湖南卫视国际` -> `湖南卫视`),
      // explicitly excluding Phoenix TV (`凤凰卫视中文` must NOT collapse to `凤凰卫视`).
      if (!base.startsWith('凤凰')) {
        final wsMatch = _weishiPrefixRegex.firstMatch(base);
        if (wsMatch != null) {
          final ws = wsMatch.group(1)!;
          add(_canonicalAliases[ws] ?? ws);
        }
      }
    }

    // Secondary cross-aliases (only appended after direct variants)
    final snapshot = List<String>.from(candidates);
    for (final key in snapshot) {
      final extras = _fallbackCrossAliases[key];
      if (extras != null) {
        for (final extra in extras) {
          add(extra);
        }
      }
    }

    return candidates;
  }

  /// Build secondary index keys for an EPG `<channel>` display-name so lookups
  /// work in both directions (e.g. EPG has `纬来体育台`, playlist asks for
  /// `纬来体育`; EPG has `iHOT爱体育`, playlist asks for `爱体育`).
  ///
  /// Callers should insert these only via `putIfAbsent` after all primary keys
  /// are indexed so secondary aliases can never shadow an exact primary channel.
  static List<String> buildSecondaryIndexKeys(String displayName) {
    final primary = normalizeStrict(displayName);
    if (primary.isEmpty) return const [];

    final secondary = <String>[];
    void add(String value) {
      if (value.isNotEmpty && value != primary && !secondary.contains(value)) {
        secondary.add(value);
      }
    }

    final noBrackets = normalizeStrict(displayName, stripAllBrackets: true);
    add(noBrackets);

    final noSuffix = _stripStationSuffix(primary);
    if (noSuffix != null) add(noSuffix);

    final brandMatch = _brandPrefixRegex.firstMatch(primary);
    if (brandMatch != null && brandMatch.group(1)!.length >= 2) {
      add(brandMatch.group(1)!);
    }

    final extras = _fallbackCrossAliases[primary];
    if (extras != null) {
      for (final extra in extras) {
        add(extra);
      }
    }

    return secondary;
  }

  static String? _stripStationSuffix(String normalized) {
    final stripped = normalized.replaceFirst(_trailingStationSuffixRegex, '');
    if (stripped != normalized && stripped.length >= 2) {
      return stripped;
    }
    return null;
  }
}
