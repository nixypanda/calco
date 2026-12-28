module Ui.DesignTokens exposing
    ( heroHeaderHeight
    , heroHeaderPaddingBottom
    , heroHeaderPaddingTop
    , heroHeaderPaddingXSmall
    , heroHeaderPaddingXWide
    , minimumTargetSize
    , plateRadiusLarge
    , plateRadiusSmall
    , radiusCard
    , radiusControl
    , radiusPill
    , radiusSmall
    , space12
    , space16
    , space2
    , space20
    , space24
    , space4
    , space8
    )

-- Interaction scale


minimumTargetSize : Int
minimumTargetSize =
    44



-- Hero media header


heroHeaderHeight : Int
heroHeaderHeight =
    118


heroHeaderPaddingTop : Int
heroHeaderPaddingTop =
    38


heroHeaderPaddingBottom : Int
heroHeaderPaddingBottom =
    space20


heroHeaderPaddingXWide : Int
heroHeaderPaddingXWide =
    space20


heroHeaderPaddingXSmall : Int
heroHeaderPaddingXSmall =
    space16



-- Spacing scale


space2 : Int
space2 =
    2


space4 : Int
space4 =
    4


space8 : Int
space8 =
    8


space12 : Int
space12 =
    12


space16 : Int
space16 =
    16


space20 : Int
space20 =
    20


space24 : Int
space24 =
    24



-- Border radius scale


radiusSmall : Int
radiusSmall =
    8


radiusControl : Int
radiusControl =
    12


radiusCard : Int
radiusCard =
    16


radiusPill : Int
radiusPill =
    999



-- Ringo's Plate: 28 at 120px and above, 20 below.


plateRadiusLarge : Int
plateRadiusLarge =
    28


plateRadiusSmall : Int
plateRadiusSmall =
    20
