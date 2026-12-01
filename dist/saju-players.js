// Official KBO player-directory snapshot. No user or player birth dates are stored here.
import{validateSummary,dominant}from'./saju-core.js?v=20261201-saju';
export const PLAYER_DATA_DATE='2026-12-01';
export const PLAYER_POOLS={
  "kia": [
    {
      "name": "김도영",
      "position": "내야수",
      "playerId": "52605",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=52605"
    },
    {
      "name": "나성범",
      "position": "외야수",
      "playerId": "62947",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=62947"
    },
    {
      "name": "양현종",
      "position": "투수",
      "playerId": "77637",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=77637"
    },
    {
      "name": "김선빈",
      "position": "내야수",
      "playerId": "78603",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=78603"
    },
    {
      "name": "정해영",
      "position": "투수",
      "playerId": "50662",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=50662"
    }
  ],
  "samsung": [
    {
      "name": "김영웅",
      "position": "내야수",
      "playerId": "52430",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=52430"
    },
    {
      "name": "최형우",
      "position": "외야수",
      "playerId": "72443",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=72443"
    },
    {
      "name": "강민호",
      "position": "포수",
      "playerId": "74540",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=74540"
    },
    {
      "name": "이재현",
      "position": "내야수",
      "playerId": "52415",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=52415"
    },
    {
      "name": "김지찬",
      "position": "외야수",
      "playerId": "50458",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=50458"
    }
  ],
  "lg": [
    {
      "name": "문보경",
      "position": "내야수",
      "playerId": "69102",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=69102"
    },
    {
      "name": "오지환",
      "position": "내야수",
      "playerId": "79109",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=79109"
    },
    {
      "name": "박해민",
      "position": "외야수",
      "playerId": "62415",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=62415"
    },
    {
      "name": "신민재",
      "position": "내야수",
      "playerId": "65207",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=65207"
    },
    {
      "name": "임찬규",
      "position": "투수",
      "playerId": "61101",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=61101"
    }
  ],
  "doosan": [
    {
      "name": "김택연",
      "position": "투수",
      "playerId": "54263",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=54263"
    },
    {
      "name": "양석환",
      "position": "내야수",
      "playerId": "64153",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=64153"
    },
    {
      "name": "곽빈",
      "position": "투수",
      "playerId": "68220",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=68220"
    },
    {
      "name": "박찬호",
      "position": "내야수",
      "playerId": "64646",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=64646"
    },
    {
      "name": "강승호",
      "position": "내야수",
      "playerId": "63123",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=63123"
    }
  ],
  "kt": [
    {
      "name": "안현민",
      "position": "외야수",
      "playerId": "52001",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=52001"
    },
    {
      "name": "김현수",
      "position": "외야수",
      "playerId": "76290",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=76290"
    },
    {
      "name": "고영표",
      "position": "투수",
      "playerId": "64001",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=64001"
    },
    {
      "name": "최원준",
      "position": "외야수",
      "playerId": "66606",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=66606"
    },
    {
      "name": "소형준",
      "position": "투수",
      "playerId": "50030",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=50030"
    }
  ],
  "ssg": [
    {
      "name": "고명준",
      "position": "내야수",
      "playerId": "51868",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=51868"
    },
    {
      "name": "최정",
      "position": "내야수",
      "playerId": "75847",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=75847"
    },
    {
      "name": "김광현",
      "position": "투수",
      "playerId": "77829",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=77829"
    },
    {
      "name": "박성한",
      "position": "내야수",
      "playerId": "67893",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=67893"
    },
    {
      "name": "조병현",
      "position": "투수",
      "playerId": "51897",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=51897"
    }
  ],
  "lotte": [
    {
      "name": "윤동희",
      "position": "외야수",
      "playerId": "52591",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=52591"
    },
    {
      "name": "고승민",
      "position": "내야수",
      "playerId": "69517",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=69517"
    },
    {
      "name": "전준우",
      "position": "외야수",
      "playerId": "78513",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=78513"
    },
    {
      "name": "김원중",
      "position": "투수",
      "playerId": "62528",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=62528"
    },
    {
      "name": "박세웅",
      "position": "투수",
      "playerId": "64021",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=64021"
    }
  ],
  "nc": [
    {
      "name": "김주원",
      "position": "내야수",
      "playerId": "51907",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=51907"
    },
    {
      "name": "박건우",
      "position": "외야수",
      "playerId": "79215",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=79215"
    },
    {
      "name": "박민우",
      "position": "내야수",
      "playerId": "62907",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=62907"
    },
    {
      "name": "김형준",
      "position": "포수",
      "playerId": "68912",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=68912"
    },
    {
      "name": "구창모",
      "position": "투수",
      "playerId": "65933",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=65933"
    }
  ],
  "hanwha": [
    {
      "name": "노시환",
      "position": "내야수",
      "playerId": "69737",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=69737"
    },
    {
      "name": "강백호",
      "position": "내야수",
      "playerId": "68050",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=68050"
    },
    {
      "name": "류현진",
      "position": "투수",
      "playerId": "76715",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=76715"
    },
    {
      "name": "채은성",
      "position": "내야수",
      "playerId": "79192",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=79192"
    },
    {
      "name": "문동주",
      "position": "투수",
      "playerId": "52701",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=52701"
    }
  ],
  "kiwoom": [
    {
      "name": "이주형",
      "position": "외야수",
      "playerId": "50167",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=50167"
    },
    {
      "name": "김건희",
      "position": "포수",
      "playerId": "53312",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=53312"
    },
    {
      "name": "서건창",
      "position": "내야수",
      "playerId": "78168",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=78168"
    },
    {
      "name": "최주환",
      "position": "내야수",
      "playerId": "76267",
      "source": "https://www.koreabaseball.com/Record/Player/HitterDetail/Basic.aspx?playerId=76267"
    },
    {
      "name": "안우진",
      "position": "투수",
      "playerId": "68341",
      "source": "https://www.koreabaseball.com/Record/Player/PitcherDetail/Basic.aspx?playerId=68341"
    }
  ]
};
const REASONS=['새로운 변화와 성장을 즐기는 기운이 있어요. {name} 선수의 작은 변화와 좋은 플레이를 하나씩 찾아보는 응원을 추천해요.','생각과 감정을 힘 있게 표현하는 기운이 있어요. {name} 선수가 승부에 집중하는 순간을 함께 응원해 보세요.','차분하게 꾸준히 함께하는 기운이 있어요. {name} 선수가 한 경기씩 자기 역할을 해내는 모습을 지켜보는 응원을 추천해요.','작은 차이와 세밀한 움직임을 즐기는 기운이 있어요. {name} 선수의 경기 속 선택을 자세히 살펴보세요.','경기 흐름에 깊이 몰입하는 기운이 있어요. {name} 선수의 플레이가 분위기를 바꾸는 순간을 함께 즐겨보세요.'];
export function pickSajuPlayer(summary,teamId){validateSummary(summary);const index=dominant(summary),player=PLAYER_POOLS[teamId]?.[index];return player?{...player,reason:REASONS[index].replace('{name}',player.name)}:null;}
