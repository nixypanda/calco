module Ui.Ringo exposing (Body(..), Config, Pose(..), Ring(..), config, view, withBody, withRing)

{-| Ringo, the CalCo mascot: a face inside a progress ring, with little legs
and two floating mitten hands.

The SVG is a 200 x 200 canvas scaled to `size`. Ringo is always hidden from
assistive technology: the copy next to him carries the meaning. Only the ring
track and the darker props follow light/dark mode; every other colour is a fixed
CalCo identity token. At most one Ringo is on a screen, which keeps the pose-and-size
gradient ids unique.

-}

import Element exposing (Element)
import Html.Attributes
import Svg
    exposing
        ( Svg
        , circle
        , defs
        , ellipse
        , g
        , line
        , linearGradient
        , path
        , rect
        , stop
        , svg
        , text
        , text_
        )
import Svg.Attributes as SvgA
import Ui.Theme as Theme exposing (Theme)



-- Public API


type Pose
    = Idle
    | Loading
    | NotFound
    | Unreachable
    | Offline
    | ServerError
    | SignedOut
    | Forbidden
    | RateLimited
    | Maintenance
    | Empty
    | Celebrate
    | Stuffed
    | Hungry
    | Eating
    | Strong


type Ring
    = Decorative
    | Macros { fat : Float, protein : Float, carbs : Float }


type Body
    = Normal
    | Fat Float


type Config
    = Config Options


type alias Options =
    { pose : Pose
    , size : Int
    , ring : Ring
    , body : Body
    }


config : Pose -> Int -> Config
config pose size =
    Config { pose = pose, size = size, ring = Decorative, body = Normal }


withRing : Ring -> Config -> Config
withRing ring (Config options) =
    Config { options | ring = ring }


withBody : Body -> Config -> Config
withBody body (Config options) =
    Config { options | body = body }


view : Theme -> Config -> Element msg
view theme (Config options) =
    Element.html (svg (rootAttributes options) (canvas theme options))


rootAttributes : Options -> List (Svg.Attribute msg)
rootAttributes options =
    let
        period : Float
        period =
            Tuple.first (blinkTiming options.pose)

        delay : Float
        delay =
            Tuple.second (blinkTiming options.pose)
    in
    [ SvgA.viewBox "0 0 200 200"
    , SvgA.width (String.fromInt options.size)
    , SvgA.height (String.fromInt options.size)
    , SvgA.overflow "visible"
    , Html.Attributes.attribute "aria-hidden" "true"
    , Html.Attributes.attribute "focusable" "false"
    , Html.Attributes.attribute "data-testid" "ringo"
    , Html.Attributes.attribute "data-ringo-pose" (poseKey options.pose)
    , Html.Attributes.attribute "data-ringo-body" (bodyName options)
    , SvgA.class ("ui-ringo ui-ringo--" ++ poseKey options.pose)
    , Html.Attributes.attribute "style"
        ("--ringo-blink:"
            ++ String.fromFloat period
            ++ "s;--ringo-bd:-"
            ++ String.fromFloat delay
            ++ "s"
        )
    ]


canvas : Theme -> Options -> List (Svg msg)
canvas theme options =
    [ defs [] [ faceGradient options ]
    , ground options
    , figure theme options
    ]
        ++ overlayNodes theme options


ground : Options -> Svg msg
ground options =
    ellipse
        [ SvgA.class "ui-ringo-ground"
        , SvgA.cx "100"
        , SvgA.cy "189"
        , SvgA.rx
            (if options.pose == Stuffed then
                "59"

             else
                "46"
            )
        , SvgA.ry "6"
        , SvgA.fill "#000"
        , SvgA.opacity ".12"
        ]
        []


faceGradient : Options -> Svg msg
faceGradient options =
    linearGradient
        [ SvgA.id (gradientId options)
        , SvgA.x1 "0"
        , SvgA.y1 "0"
        , SvgA.x2 "0"
        , SvgA.y2 "1"
        ]
        [ stop [ SvgA.offset "0", SvgA.stopColor "#FFFFFF" ] []
        , stop [ SvgA.offset "1", SvgA.stopColor tint ] []
        ]


{-| Unique per pose and size: at most one Ringo is on a screen.
-}
gradientId : Options -> String
gradientId options =
    "ringo-" ++ poseKey options.pose ++ "-" ++ String.fromInt options.size


figure : Theme -> Options -> Svg msg
figure theme options =
    case options.pose of
        Stuffed ->
            g []
                (g
                    [ SvgA.class "ui-ringo-seated"
                    , SvgA.transform "translate(0 18)"
                    ]
                    [ g [ SvgA.class "ui-ringo-fig" ] [ napBody theme options ] ]
                    :: soles options
                )

        _ ->
            figureBody theme options


{-| Only the ring and face widen. The eyes, cheeks and mouth keep their
proportions, so the face stays readable on the wide body.
-}
napBody : Theme -> Options -> Svg msg
napBody theme options =
    g [ SvgA.class "ui-ringo-body" ]
        (g
            [ SvgA.class "ui-ringo-fat"
            , SvgA.transform "translate(100 104) scale(1.3 0.95) translate(-100 -104)"
            ]
            (ringLayer theme options ++ [ face options ])
            :: g
                [ SvgA.class "ui-ringo-features"
                , SvgA.transform "translate(100 99) scale(1.1) translate(-100 -104)"
                ]
                (look options :: cheeks 1.25 ++ [ mouthGroup options ])
            :: hands theme options
        )


{-| He sits facing the viewer, so only the soles of his feet show.
-}
soles : Options -> List (Svg msg)
soles options =
    if options.size < 28 then
        []

    else
        [ sole 58 -16, sole 142 16 ]


sole : Int -> Int -> Svg msg
sole x tilt =
    g
        [ SvgA.class "ui-ringo-sole"
        , SvgA.transform
            ("translate("
                ++ String.fromInt x
                ++ " 178) rotate("
                ++ String.fromInt tilt
                ++ ")"
            )
        ]
        [ ellipse [ SvgA.rx "13.5", SvgA.ry "16.5", SvgA.fill limb ] []
        , ellipse
            [ SvgA.cy "3"
            , SvgA.rx "7"
            , SvgA.ry "8.5"
            , SvgA.fill "#fff"
            , SvgA.opacity ".3"
            ]
            []
        ]


figureBody : Theme -> Options -> Svg msg
figureBody theme options =
    g [ SvgA.class "ui-ringo-fig" ]
        (legs options ++ [ fatGroup theme options ])


fatGroup : Theme -> Options -> Svg msg
fatGroup theme options =
    case bodyFatTransform options.body of
        Just transform ->
            g
                [ SvgA.class "ui-ringo-fat"
                , SvgA.transform transform
                ]
                [ bodyGroup theme options ]

        Nothing ->
            bodyGroup theme options


bodyGroup : Theme -> Options -> Svg msg
bodyGroup theme options =
    g [ SvgA.class "ui-ringo-body" ]
        (ringLayer theme options
            ++ face options
            :: bibNodes options
            ++ features options
            ++ hatNodes options
            ++ headbandNodes options
            ++ hands theme options
        )


{-| The hungry face moves up to make room for the bib under his mouth.
-}
features : Options -> List (Svg msg)
features options =
    let
        nodes : List (Svg msg)
        nodes =
            look options :: cheeks 1 ++ [ mouthGroup options ]
    in
    case options.pose of
        Hungry ->
            [ g
                [ SvgA.class "ui-ringo-features"
                , SvgA.transform "translate(0 -5)"
                ]
                nodes
            ]

        _ ->
            nodes


legs : Options -> List (Svg msg)
legs options =
    if options.size < 28 then
        []

    else
        [ leg "l" 88 -2 -2
        , leg "r" 112 2 2
        ]


leg : String -> Int -> Int -> Int -> Svg msg
leg side x dx footDx =
    g [ SvgA.class ("ui-ringo-leg ui-ringo-leg-" ++ side) ]
        [ line
            [ SvgA.x1 (String.fromInt x)
            , SvgA.y1 "160"
            , SvgA.x2 (String.fromInt (x + dx))
            , SvgA.y2 "182"
            , SvgA.stroke limb
            , SvgA.strokeWidth "9"
            , SvgA.strokeLinecap "round"
            ]
            []
        , ellipse
            [ SvgA.cx (String.fromInt (x + dx + footDx))
            , SvgA.cy "184"
            , SvgA.rx "8"
            , SvgA.ry "4.5"
            , SvgA.fill limb
            ]
            []
        ]


hands : Theme -> Options -> List (Svg msg)
hands theme options =
    if options.size < 40 then
        []

    else
        let
            spec : PoseSpec
            spec =
                poseSpec options.pose

            left : ( Float, Float )
            left =
                Tuple.first spec.hands

            right : ( Float, Float )
            right =
                Tuple.second spec.hands

            colours : PropColours
            colours =
                propColours theme
        in
        [ handGroup "l" left (propNodes colours spec.leftProp ++ [ mittHand ])
        , handGroup "r" right (rightHandContent colours spec.prop)
        ]


handGroup : String -> ( Float, Float ) -> List (Svg msg) -> Svg msg
handGroup side ( x, y ) content =
    g
        [ SvgA.class ("ui-ringo-hand ui-ringo-hand-" ++ side)
        , SvgA.transform
            ("translate("
                ++ String.fromFloat x
                ++ " "
                ++ String.fromFloat y
                ++ ")"
                ++ mirrorSide side
            )
        ]
        [ g [ SvgA.class "ui-ringo-hand-anim" ] content ]


mirrorSide : String -> String
mirrorSide side =
    if side == "r" then
        " scale(-1 1)"

    else
        ""


rightHandContent : PropColours -> Maybe Prop -> List (Svg msg)
rightHandContent colours prop =
    case prop of
        Just Palm ->
            [ palmHand ]

        _ ->
            propNodes colours prop ++ [ mittHand ]


propNodes : PropColours -> Maybe Prop -> List (Svg msg)
propNodes colours prop =
    case prop of
        Just Fork ->
            [ forkProp ]

        Just Plug ->
            [ plugProp colours ]

        Just Wrench ->
            [ wrenchProp ]

        Just Plate ->
            [ plateProp ]

        Just TableFork ->
            [ tableForkProp ]

        Just Spoon ->
            [ spoonProp ]

        Just Dumbbell ->
            [ dumbbellProp colours ]

        _ ->
            []


mittHand : Svg msg
mittHand =
    g []
        [ circle [ SvgA.r "9.5", SvgA.fill limb ] []
        , circle [ SvgA.cx "-7", SvgA.cy "-4", SvgA.r "4.6", SvgA.fill limb ] []
        , circle
            [ SvgA.cx "-2.5"
            , SvgA.cy "-3.5"
            , SvgA.r "2.6"
            , SvgA.fill "#fff"
            , SvgA.opacity ".35"
            ]
            []
        ]


palmHand : Svg msg
palmHand =
    g
        [ Html.Attributes.attribute "data-ringo-prop" "palm" ]
        (List.concat
            [ [ circle [ SvgA.r "10.5", SvgA.fill limb ] [] ]
            , List.indexedMap palmFinger [ -7, -2.3, 2.3, 7 ]
            , [ circle [ SvgA.cx "-12", SvgA.cy "2", SvgA.r "4", SvgA.fill limb ] [] ]
            ]
        )


palmFinger : Int -> Float -> Svg msg
palmFinger index x =
    rect
        [ SvgA.x (String.fromFloat (x - 2.2))
        , SvgA.y (String.fromFloat (-19 + abs (toFloat index - 1.5) * 2))
        , SvgA.width "4.4"
        , SvgA.height "12"
        , SvgA.rx "2.2"
        , SvgA.fill limb
        ]
        []


forkProp : Svg msg
forkProp =
    g
        [ Html.Attributes.attribute "data-ringo-prop" "fork"
        , SvgA.transform "scale(-1 1)"
        ]
        [ g
            [ SvgA.stroke forkColour
            , SvgA.strokeLinecap "round"
            , SvgA.fill "none"
            ]
            [ line
                [ SvgA.x1 "0"
                , SvgA.y1 "-2"
                , SvgA.x2 "-6"
                , SvgA.y2 "-32"
                , SvgA.strokeWidth "3"
                ]
                []
            , path
                [ SvgA.d "M-12 -34 L-11 -45 M-6 -34 L-6 -46 M0 -34 L-1 -45"
                , SvgA.strokeWidth "2.4"
                ]
                []
            , path
                [ SvgA.d "M-12 -35 Q-6 -28 0 -35"
                , SvgA.strokeWidth "2.4"
                ]
                []
            ]
        ]


{-| Held upright, unlike the loading `forkProp`, which leans towards his mouth.
-}
tableForkProp : Svg msg
tableForkProp =
    g [ Html.Attributes.attribute "data-ringo-prop" "table-fork" ]
        [ cutleryHandle
        , path
            [ SvgA.d "M-7 -46 L-7 -37 Q-7 -31 0 -31 Q7 -31 7 -37 L7 -46 M0 -46 L0 -32"
            , SvgA.stroke forkColour
            , SvgA.strokeWidth "2.8"
            , SvgA.strokeLinecap "round"
            , SvgA.fill "none"
            ]
            []
        ]


spoonProp : Svg msg
spoonProp =
    g [ Html.Attributes.attribute "data-ringo-prop" "spoon" ]
        [ cutleryHandle
        , ellipse [ SvgA.cy "-40", SvgA.rx "7", SvgA.ry "9.5", SvgA.fill forkColour ] []
        , ellipse
            [ SvgA.cx "-1.5"
            , SvgA.cy "-41"
            , SvgA.rx "3.5"
            , SvgA.ry "6"
            , SvgA.fill "#C9D0D8"
            ]
            []
        ]


cutleryHandle : Svg msg
cutleryHandle =
    line
        [ SvgA.x1 "0"
        , SvgA.y1 "-4"
        , SvgA.x2 "0"
        , SvgA.y2 "-32"
        , SvgA.stroke forkColour
        , SvgA.strokeWidth "3.4"
        , SvgA.strokeLinecap "round"
        ]
        []


dumbbellProp : PropColours -> Svg msg
dumbbellProp colours =
    g
        [ Html.Attributes.attribute "data-ringo-prop" "dumbbell"
        , SvgA.transform "rotate(-12)"
        ]
        [ line
            [ SvgA.x1 "-17"
            , SvgA.y1 "0"
            , SvgA.x2 "17"
            , SvgA.y2 "0"
            , SvgA.stroke colours.dumbbellBar
            , SvgA.strokeWidth "4.5"
            ]
            []
        , dumbbellWeight colours "-24"
        , dumbbellWeight colours "16"
        ]


dumbbellWeight : PropColours -> String -> Svg msg
dumbbellWeight colours x =
    rect
        [ SvgA.x x
        , SvgA.y "-11"
        , SvgA.width "8"
        , SvgA.height "22"
        , SvgA.rx "3"
        , SvgA.fill colours.dumbbellWeight
        ]
        []


plugProp : PropColours -> Svg msg
plugProp colours =
    g
        [ Html.Attributes.attribute "data-ringo-prop" "plug"
        , SvgA.transform "scale(-1 1)"
        ]
        [ path
            [ SvgA.d "M-2 8 C4 36 -18 52 -44 60"
            , SvgA.stroke colours.plugCable
            , SvgA.strokeWidth "3.2"
            , SvgA.fill "none"
            , SvgA.strokeLinecap "round"
            ]
            []
        , rect
            [ SvgA.x "-9"
            , SvgA.y "-9"
            , SvgA.width "17"
            , SvgA.height "17"
            , SvgA.rx "4"
            , SvgA.fill colours.plug
            ]
            []
        , rect
            [ SvgA.x "8"
            , SvgA.y "-6"
            , SvgA.width "8"
            , SvgA.height "3.2"
            , SvgA.rx "1.2"
            , SvgA.fill "#B8C0CC"
            ]
            []
        , rect
            [ SvgA.x "8"
            , SvgA.y "1.5"
            , SvgA.width "8"
            , SvgA.height "3.2"
            , SvgA.rx "1.2"
            , SvgA.fill "#B8C0CC"
            ]
            []
        , g
            [ SvgA.stroke "#FFB020"
            , SvgA.strokeWidth "2.6"
            , SvgA.strokeLinecap "round"
            ]
            [ path [ SvgA.class "ui-ringo-spark", SvgA.d "M22 -12 L27 -17" ] []
            , path [ SvgA.class "ui-ringo-spark", SvgA.d "M24 -1 L31 -1" ] []
            , path [ SvgA.class "ui-ringo-spark", SvgA.d "M22 10 L27 15" ] []
            ]
        ]


wrenchProp : Svg msg
wrenchProp =
    g
        [ Html.Attributes.attribute "data-ringo-prop" "wrench"
        , SvgA.transform "scale(-1 1)"
        , SvgA.fill "#8A94A6"
        ]
        [ path
            [ SvgA.d "M2 -2 L18 -22"
            , SvgA.stroke "#8A94A6"
            , SvgA.strokeWidth "6"
            , SvgA.strokeLinecap "round"
            ]
            []
        , circle [ SvgA.cx "21", SvgA.cy "-27", SvgA.r "8.5" ] []
        , rect
            [ SvgA.x "18"
            , SvgA.y "-38"
            , SvgA.width "7"
            , SvgA.height "8"
            , SvgA.fill "var(--ui-card, #FFFFFF)"
            , SvgA.transform "rotate(40 21 -33)"
            ]
            []
        ]


plateProp : Svg msg
plateProp =
    g
        [ Html.Attributes.attribute "data-ringo-prop" "plate"
        , SvgA.transform "translate(-18 -14)"
        ]
        [ circle
            [ SvgA.r "17"
            , SvgA.fill "#FFFFFF"
            , SvgA.stroke "#2CC5C9"
            , SvgA.strokeWidth "3"
            ]
            []
        , circle
            [ SvgA.r "11"
            , SvgA.fill "none"
            , SvgA.stroke "#E3F4F4"
            , SvgA.strokeWidth "2"
            ]
            []
        ]


ringLayer : Theme -> Options -> List (Svg msg)
ringLayer theme options =
    track theme :: arcNodes options


track : Theme -> Svg msg
track theme =
    circle
        [ SvgA.class "ui-ringo-track"
        , SvgA.cx "100"
        , SvgA.cy "104"
        , SvgA.r "62"
        , SvgA.fill "none"
        , SvgA.stroke (trackColour theme)
        , SvgA.strokeWidth "12"
        ]
        []


trackColour : Theme -> String
trackColour theme =
    case theme.mode of
        Theme.Light ->
            trackLight

        Theme.Dark ->
            trackDark


arcNodes : Options -> List (Svg msg)
arcNodes options =
    case (poseSpec options.pose).ringMode of
        Progress ->
            [ g [ SvgA.class "ui-ringo-arcs" ] (macroArcs (macroFractions options)) ]

        Full ->
            [ g [ SvgA.class "ui-ringo-arcs" ] (macroArcs [ 1, 1, 1 ]) ]

        Broken ->
            [ g [ SvgA.class "ui-ringo-arcs" ] [ brokenArc ] ]

        Dim ->
            []


macroFractions : Options -> List Float
macroFractions options =
    case options.pose of
        Celebrate ->
            [ 1, 1, 1 ]

        _ ->
            case options.ring of
                Decorative ->
                    defaultMacroFractions

                Macros fractions ->
                    [ clamp 0 1 fractions.fat
                    , clamp 0 1 fractions.protein
                    , clamp 0 1 fractions.carbs
                    ]


macroArcs : List Float -> List (Svg msg)
macroArcs fractions =
    List.indexedMap macroArc fractions


macroArc : Int -> Float -> Svg msg
macroArc index fraction =
    circle
        [ SvgA.cx "100"
        , SvgA.cy "104"
        , SvgA.r "62"
        , SvgA.fill "none"
        , SvgA.stroke (macroColour index)
        , SvgA.strokeWidth "12"
        , SvgA.strokeLinecap "round"
        , SvgA.strokeDasharray (arcDash fraction)
        , SvgA.transform
            ("rotate("
                ++ String.fromInt (-90 + index * 120 + 3)
                ++ " 100 104)"
            )
        ]
        []


macroColour : Int -> String
macroColour index =
    case index of
        0 ->
            fatColour

        1 ->
            proteinColour

        _ ->
            carbsColour


arcDash : Float -> String
arcDash fraction =
    String.fromFloat (macroSegmentLength * fraction)
        ++ " "
        ++ String.fromFloat ringCircumference


brokenArc : Svg msg
brokenArc =
    circle
        [ SvgA.cx "100"
        , SvgA.cy "104"
        , SvgA.r "62"
        , SvgA.fill "none"
        , SvgA.stroke brokenArcColour
        , SvgA.strokeWidth "12"
        , SvgA.strokeLinecap "round"
        , SvgA.strokeDasharray "40 26"
        , SvgA.opacity ".7"
        , SvgA.transform "rotate(-90 100 104)"
        ]
        []


face : Options -> Svg msg
face options =
    circle
        [ SvgA.class "ui-ringo-face"
        , SvgA.cx "100"
        , SvgA.cy "104"
        , SvgA.r "46"
        , SvgA.fill ("url(#" ++ gradientId options ++ ")")
        ]
        []


look : Options -> Svg msg
look options =
    let
        spec : PoseSpec
        spec =
            poseSpec options.pose
    in
    g [ SvgA.class "ui-ringo-look" ]
        [ g [ SvgA.class (eyesClass spec.eyes) ] (eyeShapes spec.eyes) ]


eyesClass : Eye -> String
eyesClass eye =
    case eye of
        Open ->
            "ui-ringo-eyes"

        Up ->
            "ui-ringo-eyes"

        _ ->
            "ui-ringo-eyes ui-ringo-no-blink"


eyeShapes : Eye -> List (Svg msg)
eyeShapes eye =
    case eye of
        Open ->
            List.concatMap openEye [ 85, 115 ]

        Up ->
            List.concatMap upEye [ 85, 115 ]

        Closed ->
            [ eyePath "M78.8 97 Q85 103.3 91.2 97"
            , eyePath "M108.8 97 Q115 103.3 121.2 97"
            ]

        Happy ->
            [ eyePath "M78.8 100.6 Q85 92.7 91.2 100.6"
            , eyePath "M108.8 100.6 Q115 92.7 121.2 100.6"
            ]

        X ->
            [ eyePath "M80.5 93.5 L89.5 102.5 M89.5 93.5 L80.5 102.5"
            , eyePath "M110.5 93.5 L119.5 102.5 M119.5 93.5 L110.5 102.5"
            ]

        Squeeze ->
            [ eyePath "M80 93.5 L89.5 98 L80 102.5"
            , eyePath "M120 93.5 L110.5 98 L120 102.5"
            ]


openEye : Float -> List (Svg msg)
openEye x =
    [ circle [ SvgA.cx (String.fromFloat x), SvgA.cy "98", SvgA.r "5.8", SvgA.fill ink ] []
    , circle
        [ SvgA.cx (String.fromFloat (x + 2))
        , SvgA.cy "95.9"
        , SvgA.r "1.9"
        , SvgA.fill "#fff"
        ]
        []
    ]


upEye : Float -> List (Svg msg)
upEye x =
    [ circle [ SvgA.cx (String.fromFloat x), SvgA.cy "95.5", SvgA.r "5.8", SvgA.fill ink ] []
    , circle
        [ SvgA.cx (String.fromFloat (x + 1.8))
        , SvgA.cy "93"
        , SvgA.r "2"
        , SvgA.fill "#fff"
        ]
        []
    ]


eyePath : String -> Svg msg
eyePath d =
    path
        [ SvgA.d d
        , SvgA.stroke ink
        , SvgA.strokeWidth "3.12"
        , SvgA.fill "none"
        , SvgA.strokeLinecap "round"
        , SvgA.strokeLinejoin "round"
        ]
        []


cheeks : Float -> List (Svg msg)
cheeks scale =
    [ cheek scale 76, cheek scale 124 ]


cheek : Float -> Int -> Svg msg
cheek scale x =
    ellipse
        [ SvgA.class "ui-ringo-cheek"
        , SvgA.cx (String.fromInt x)
        , SvgA.cy "111"
        , SvgA.rx (String.fromFloat (7.5 * scale))
        , SvgA.ry (String.fromFloat (4.5 * scale))
        , SvgA.fill cheekColour
        , SvgA.opacity ".45"
        ]
        []


mouthGroup : Options -> Svg msg
mouthGroup options =
    g [ SvgA.class "ui-ringo-mouth" ]
        (mouthShapes (poseSpec options.pose).mouth)


mouthShapes : Mouth -> List (Svg msg)
mouthShapes kind =
    case kind of
        Smile ->
            [ mouthPath smileMouth ]

        Lick ->
            [ mouthPath smileMouth
            , path
                [ SvgA.class "ui-ringo-tongue"
                , SvgA.d "M101 119.5 Q102 127 106.5 125 Q109.5 123 107 117.5 Z"
                , SvgA.fill "#FF7A9C"
                ]
                []
            ]

        Big ->
            [ path
                [ SvgA.d bigMouth
                , SvgA.fill ink
                , SvgA.stroke ink
                , SvgA.strokeWidth "2"
                , SvgA.strokeLinejoin "round"
                ]
                []
            , ellipse
                [ SvgA.cx "100"
                , SvgA.cy "121"
                , SvgA.rx "4"
                , SvgA.ry "2.3"
                , SvgA.fill cheekColour
                ]
                []
            ]

        Chew ->
            [ path
                [ SvgA.d chewMouth
                , SvgA.fill ink
                , SvgA.stroke ink
                , SvgA.strokeWidth "2"
                , SvgA.strokeLinejoin "round"
                ]
                []
            ]

        Round ->
            [ ellipse
                [ SvgA.cx "100"
                , SvgA.cy "117"
                , SvgA.rx "3.6"
                , SvgA.ry "4.5"
                , SvgA.fill ink
                ]
                []
            ]

        Wobbly ->
            [ mouthPath wobblyMouth ]

        Flat ->
            [ mouthPath flatMouth ]


mouthPath : String -> Svg msg
mouthPath d =
    path
        [ SvgA.d d
        , SvgA.stroke ink
        , SvgA.strokeWidth "3.15"
        , SvgA.fill "none"
        , SvgA.strokeLinecap "round"
        , SvgA.strokeLinejoin "round"
        ]
        []


{-| The reference rounds every mouth point with `toFixed(1)`, so these are its
exact strings rather than recomputed coordinates.
-}
smileMouth : String
smileMouth =
    "M93.7 115.1 Q100.0 121.4 106.3 115.1"


bigMouth : String
bigMouth =
    "M90.1 112.4 Q100.0 129.5 109.9 112.4 Z"


chewMouth : String
chewMouth =
    "M92.8 114.2 Q100.0 123.2 107.2 114.2 Z"


wobblyMouth : String
wobblyMouth =
    "M91.9 116.9 Q96.0 112.4 100.0 116.9 Q104.0 121.4 108.1 116.9"


flatMouth : String
flatMouth =
    "M94.6 116.0 L105.4 116.0"


overlayNodes : Theme -> Options -> List (Svg msg)
overlayNodes theme options =
    List.filterMap (overlayNode (propColours theme) options.pose) (poseSpec options.pose).overlays


overlayNode : PropColours -> Pose -> Overlay -> Maybe (Svg msg)
overlayNode colours pose overlay =
    case overlay of
        Question ->
            Just (questionOverlay colours)

        Sweat ->
            Just sweatOverlay

        Cloud ->
            Just cloudOverlay

        Zzz ->
            Just (zzzOverlay colours pose)

        Hat ->
            Nothing

        Sparkles ->
            Just sparklesOverlay


hatNodes : Options -> List (Svg msg)
hatNodes options =
    if List.member Hat (poseSpec options.pose).overlays then
        [ path [ SvgA.d "M64 48 Q100 4 136 48 Z", SvgA.fill "#FFC531" ] []
        , rect
            [ SvgA.x "96.5"
            , SvgA.y "16"
            , SvgA.width "7"
            , SvgA.height "31"
            , SvgA.rx "3.5"
            , SvgA.fill "#F0A500"
            ]
            []
        , rect
            [ SvgA.x "56"
            , SvgA.y "44"
            , SvgA.width "88"
            , SvgA.height "9"
            , SvgA.rx "4.5"
            , SvgA.fill "#F0A500"
            ]
            []
        ]

    else
        []


{-| Drawn behind the features, so the tongue stays on top.
-}
bibNodes : Options -> List (Svg msg)
bibNodes options =
    if options.pose == Hungry then
        [ path
            [ SvgA.class "ui-ringo-bib"
            , SvgA.d "M70 125 Q100 133 130 125 Q124 153 100 155 Q76 153 70 125 Z"
            , SvgA.fill "#fff"
            , SvgA.stroke proteinColour
            , SvgA.strokeWidth "2.6"
            , SvgA.strokeLinejoin "round"
            ]
            []
        , path
            [ SvgA.d "M100 148 C91 142 94 135 100 139 C106 135 109 142 100 148 Z"
            , SvgA.fill proteinColour
            ]
            []
        ]

    else
        []


headbandNodes : Options -> List (Svg msg)
headbandNodes options =
    if options.pose == Strong then
        [ path
            [ SvgA.class "ui-ringo-headband"
            , SvgA.d "M66 73 Q100 63 134 73 L142.5 87.5 Q100 77 57.5 87.5 Z"
            , SvgA.fill proteinColour
            ]
            []
        , path
            [ SvgA.d "M61.6 80 Q100 70.5 138.4 80"
            , SvgA.stroke "#fff"
            , SvgA.strokeWidth "1.6"
            , SvgA.fill "none"
            ]
            []
        ]

    else
        []


questionOverlay : PropColours -> Svg msg
questionOverlay colours =
    text_
        [ SvgA.class "ui-ringo-q"
        , SvgA.x "158"
        , SvgA.y "50"
        , SvgA.fontSize "34"
        , SvgA.fontWeight "800"
        , SvgA.fill colours.question
        , SvgA.fontFamily "ui-rounded, system-ui"
        ]
        [ text "?" ]


sweatOverlay : Svg msg
sweatOverlay =
    path
        [ SvgA.class "ui-ringo-sweat"
        , SvgA.d "M158 62 q7 10 0 14 q-7 -4 0 -14z"
        , SvgA.fill "#7CC4FF"
        ]
        []


cloudOverlay : Svg msg
cloudOverlay =
    g [ SvgA.class "ui-ringo-cloud" ]
        [ path [ SvgA.d cloudPath, SvgA.fill "#B8C2CF" ] []
        , g
            [ SvgA.stroke "#7CC4FF"
            , SvgA.strokeWidth "2.6"
            , SvgA.strokeLinecap "round"
            ]
            (List.indexedMap cloudDrop [ 84, 100, 116 ])
        ]


cloudDrop : Int -> Int -> Svg msg
cloudDrop index x =
    line
        [ SvgA.class ("ui-ringo-drop ui-ringo-drop-" ++ String.fromInt (index + 1))
        , SvgA.x1 (String.fromInt x)
        , SvgA.y1 "42"
        , SvgA.x2 (String.fromInt (x - 2))
        , SvgA.y2 "48"
        ]
        []


zzzOverlay : PropColours -> Pose -> Svg msg
zzzOverlay colours pose =
    g
        [ SvgA.fontWeight "800"
        , SvgA.fill colours.zzz
        , SvgA.fontFamily "ui-rounded, system-ui"
        ]
        (case pose of
            Stuffed ->
                [ zLetter 1 16 ( 161.5, 64 ) "z"
                , zLetter 2 20 ( 172.5, 47 ) "z"
                , zLetter 3 25 ( 185, 27 ) "Z"
                ]

            _ ->
                [ zLetter 1 16 ( 148, 52 ) "z"
                , zLetter 2 20 ( 148, 52 ) "z"
                , zLetter 3 25 ( 148, 52 ) "Z"
                ]
        )


zLetter : Int -> Int -> ( Float, Float ) -> String -> Svg msg
zLetter index fontSize ( x, y ) letter =
    text_
        [ SvgA.class ("ui-ringo-z ui-ringo-z-" ++ String.fromInt index)
        , SvgA.x (String.fromFloat x)
        , SvgA.y (String.fromFloat y)
        , SvgA.fontSize (String.fromInt fontSize)
        ]
        [ text letter ]


sparklesOverlay : Svg msg
sparklesOverlay =
    g []
        [ star 1 30 96 7 "#FFC531"
        , star 2 172 98 6 "#FF8AAA"
        , star 3 100 24 6 "#7CC4FF"
        ]


star : Int -> Float -> Float -> Float -> String -> Svg msg
star index x y size colour =
    path
        [ SvgA.class ("ui-ringo-star ui-ringo-star-" ++ String.fromInt index)
        , SvgA.d (starPath x y size)
        , SvgA.fill colour
        ]
        []


starPath : Float -> Float -> Float -> String
starPath x y size =
    let
        point : Float -> Float -> String
        point px py =
            String.fromFloat px ++ " " ++ String.fromFloat py
    in
    "M"
        ++ point x (y - size)
        ++ " Q"
        ++ point x y
        ++ " "
        ++ point (x + size) y
        ++ " Q"
        ++ point x y
        ++ " "
        ++ point x (y + size)
        ++ " Q"
        ++ point x y
        ++ " "
        ++ point (x - size) y
        ++ " Q"
        ++ point x y
        ++ " "
        ++ point x (y - size)
        ++ " Z"



-- Pose table


type alias PoseSpec =
    { eyes : Eye
    , mouth : Mouth
    , ringMode : RingMode
    , hands : ( ( Float, Float ), ( Float, Float ) )
    , leftProp : Maybe Prop
    , prop : Maybe Prop
    , overlays : List Overlay
    }


type Eye
    = Open
    | Up
    | Closed
    | Happy
    | X
    | Squeeze


type Mouth
    = Smile
    | Lick
    | Big
    | Chew
    | Round
    | Wobbly
    | Flat


type RingMode
    = Progress
    | Full
    | Broken
    | Dim


type Prop
    = Fork
    | Plug
    | Wrench
    | Plate
    | Palm
    | TableFork
    | Spoon
    | Dumbbell


type Overlay
    = Question
    | Sweat
    | Cloud
    | Zzz
    | Hat
    | Sparkles


poseSpec : Pose -> PoseSpec
poseSpec pose =
    case pose of
        Idle ->
            { eyes = Open
            , mouth = Smile
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 176, 132 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = []
            }

        Loading ->
            { eyes = Open
            , mouth = Chew
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 176, 132 ) )
            , leftProp = Nothing
            , prop = Just Fork
            , overlays = []
            }

        NotFound ->
            { eyes = Open
            , mouth = Wobbly
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 150, 74 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Question ]
            }

        Unreachable ->
            { eyes = Open
            , mouth = Wobbly
            , ringMode = Dim
            , hands = ( ( 24, 132 ), ( 174, 128 ) )
            , leftProp = Nothing
            , prop = Just Plug
            , overlays = []
            }

        Offline ->
            { eyes = Up
            , mouth = Wobbly
            , ringMode = Dim
            , hands = ( ( 26, 140 ), ( 174, 140 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Cloud ]
            }

        ServerError ->
            { eyes = X
            , mouth = Round
            , ringMode = Broken
            , hands = ( ( 58, 122 ), ( 142, 122 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Sweat ]
            }

        SignedOut ->
            { eyes = Closed
            , mouth = Round
            , ringMode = Dim
            , hands = ( ( 30, 146 ), ( 170, 146 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Zzz ]
            }

        Forbidden ->
            { eyes = Open
            , mouth = Flat
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 164, 60 ) )
            , leftProp = Nothing
            , prop = Just Palm
            , overlays = []
            }

        RateLimited ->
            { eyes = Squeeze
            , mouth = Round
            , ringMode = Progress
            , hands = ( ( 74, 160 ), ( 126, 160 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Sweat ]
            }

        Maintenance ->
            { eyes = Open
            , mouth = Smile
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 176, 126 ) )
            , leftProp = Nothing
            , prop = Just Wrench
            , overlays = [ Hat ]
            }

        Empty ->
            { eyes = Up
            , mouth = Smile
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 176, 118 ) )
            , leftProp = Nothing
            , prop = Just Plate
            , overlays = []
            }

        Celebrate ->
            { eyes = Happy
            , mouth = Big
            , ringMode = Full
            , hands = ( ( 34, 50 ), ( 166, 50 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Sparkles ]
            }

        Stuffed ->
            -- Swapped sides turn the thumbs inwards, so the mitts rest on his tummy.
            { eyes = Closed
            , mouth = Smile
            , ringMode = Progress
            , hands = ( ( 124, 141 ), ( 76, 141 ) )
            , leftProp = Nothing
            , prop = Nothing
            , overlays = [ Zzz ]
            }

        Hungry ->
            { eyes = Open
            , mouth = Lick
            , ringMode = Progress
            , hands = ( ( 22, 126 ), ( 178, 126 ) )
            , leftProp = Just TableFork
            , prop = Just Spoon
            , overlays = []
            }

        Eating ->
            { eyes = Open
            , mouth = Smile
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 176, 132 ) )
            , leftProp = Nothing
            , prop = Just TableFork
            , overlays = []
            }

        Strong ->
            { eyes = Happy
            , mouth = Big
            , ringMode = Progress
            , hands = ( ( 24, 132 ), ( 180, 84 ) )
            , leftProp = Nothing
            , prop = Just Dumbbell
            , overlays = []
            }


poseKey : Pose -> String
poseKey pose =
    case pose of
        Idle ->
            "idle"

        Loading ->
            "loading"

        NotFound ->
            "not-found"

        Unreachable ->
            "unreachable"

        Offline ->
            "offline"

        ServerError ->
            "server-error"

        SignedOut ->
            "signed-out"

        Forbidden ->
            "forbidden"

        RateLimited ->
            "rate-limited"

        Maintenance ->
            "maintenance"

        Empty ->
            "empty"

        Celebrate ->
            "celebrate"

        Stuffed ->
            "stuffed"

        Hungry ->
            "hungry"

        Eating ->
            "eating"

        Strong ->
            "strong"


poseIndex : Pose -> Int
poseIndex pose =
    case pose of
        Idle ->
            0

        Loading ->
            1

        NotFound ->
            2

        Unreachable ->
            3

        Offline ->
            4

        ServerError ->
            5

        SignedOut ->
            6

        Forbidden ->
            7

        RateLimited ->
            8

        Maintenance ->
            9

        Empty ->
            10

        Celebrate ->
            11

        Stuffed ->
            12

        Hungry ->
            13

        Eating ->
            14

        Strong ->
            15


{-| Deterministic blink period and phase: no random numbers in Elm views.
The values stay in the spec's 3.6-6.6 s window.
-}
blinkTiming : Pose -> ( Float, Float )
blinkTiming pose =
    let
        index : Int
        index =
            poseIndex pose

        period : Float
        period =
            roundTenth (3.6 + toFloat (modBy 10 (index * 3 + 5)) * 0.3)

        delay : Float
        delay =
            roundTenth (0.3 + toFloat (modBy 9 (index * 7 + 3)) * 0.3)
    in
    ( period, delay )


roundTenth : Float -> Float
roundTenth value =
    toFloat (round (value * 10)) / 10



-- Body


bodyName : Options -> String
bodyName options =
    if effectiveFat options > 0 then
        "fat"

    else
        "normal"


effectiveFat : Options -> Float
effectiveFat options =
    case options.pose of
        Stuffed ->
            1

        _ ->
            case options.body of
                Normal ->
                    0

                Fat amount ->
                    clamp 0 1 amount


bodyFatTransform : Body -> Maybe String
bodyFatTransform body =
    case body of
        Normal ->
            Nothing

        Fat amount ->
            let
                value : Float
                value =
                    clamp 0 1 amount
            in
            if value <= 0 then
                Nothing

            else
                Just
                    ("translate(100 132) scale("
                        ++ String.fromFloat (1 + 0.45 * value)
                        ++ " "
                        ++ String.fromFloat (1 - 0.06 * value)
                        ++ ") translate(-100 -132)"
                    )



-- Palette (CalCo identity; ringo-spec §1-§2 and design-spec §3.4)


ink : String
ink =
    "#1C202C"


limb : String
limb =
    "#1E9F95"


{-| The reference's CalCo arc colour, kept for the serverError broken ring.
-}
brokenArcColour : String
brokenArcColour =
    "#4FD1C5"


tint : String
tint =
    "#A6F0E8"


type alias PropColours =
    { question : String
    , zzz : String
    , dumbbellBar : String
    , dumbbellWeight : String
    , plug : String
    , plugCable : String
    }


{-| The props drawn outside Ringo's light face, which need a lighter colour on
dark surfaces.
-}
propColours : Theme -> PropColours
propColours theme =
    case theme.mode of
        Theme.Light ->
            { question = "#137A72"
            , zzz = "#5A6A9C"
            , dumbbellBar = "#7C8794"
            , dumbbellWeight = "#4A5160"
            , plug = "#5B6375"
            , plugCable = "#4A5160"
            }

        Theme.Dark ->
            { question = "#4FD1C5"
            , zzz = "#9DACDB"
            , dumbbellBar = "#A9B3C0"
            , dumbbellWeight = "#8A94A6"
            , plug = "#8E98AD"
            , plugCable = "#7C879B"
            }


fatColour : String
fatColour =
    "#FFD447"


proteinColour : String
proteinColour =
    "#FF6B8E"


carbsColour : String
carbsColour =
    "#8CD867"


cheekColour : String
cheekColour =
    "#FF8AAA"


forkColour : String
forkColour =
    "#9AA5B1"


trackLight : String
trackLight =
    "#E6E3DC"


trackDark : String
trackDark =
    "#2F3833"


cloudPath : String
cloudPath =
    "M70 22 a12 12 0 0 1 22 -9 a15 15 0 0 1 28 4 a11 11 0 0 1 3 21 h-52 a9 9 0 0 1 -1 -16z"


defaultMacroFractions : List Float
defaultMacroFractions =
    [ 1, 0.6, 0.8 ]


ringCircumference : Float
ringCircumference =
    2 * pi * 62


macroSegmentLength : Float
macroSegmentLength =
    ringCircumference / 3 - 12
