module Ui.Surface exposing
    ( PanelSection
    , accentDotLabeled
    , card
    , cardFill
    , detailRow
    , formSection
    , hairline
    , heroCard
    , listRow
    , plate
    , section
    , sectionHeader
    , staticRow
    )

import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Element.Region as Region
import Html.Attributes
import I18n
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Common exposing (minWidthZero, stableColumn, testId, toCssColor, uiClass)
import Ui.DesignTokens
    exposing
        ( plateRadiusLarge
        , plateRadiusSmall
        , radiusCard
        , radiusPill
        , space12
        , space16
        , space4
        , space8
        )
import Ui.Theme exposing (Mode(..), Theme, plateStroke, withAlpha)
import Ui.Typography
    exposing
        ( caption
        , subsectionTitle
        )


surfaceShell : Theme -> List (Element msg) -> Element msg
surfaceShell theme =
    surfaceShellWith [] theme


surfaceShellWith : List (Element.Attribute msg) -> Theme -> List (Element msg) -> Element msg
surfaceShellWith extraAttrs theme children =
    Element.column
        ([ Element.width Element.fill
         , Background.color theme.card
         , Border.rounded radiusCard
         , uiClass "ui-surface"
         , testId "surface"
         ]
            ++ extraAttrs
        )
        children


card : Theme -> List (Element msg) -> Element msg
card theme children =
    surfaceShell theme
        [ Element.column
            [ Element.width Element.fill, Element.padding space16, Element.spacing space12 ]
            children
        ]


{-| A card that stretches to the height its parent offers and centers its
children vertically. Use for a whole area that carries a single empty or
placeholder message.
-}
cardFill : Theme -> List (Element msg) -> Element msg
cardFill theme children =
    surfaceShellWith [ Element.height (Element.fill |> Element.minimum 240) ]
        theme
        [ Element.el
            [ Element.width Element.fill, Element.height Element.fill ]
            (Element.column
                [ Element.centerX
                , Element.centerY
                , Element.width (Element.fill |> Element.maximum 420)
                , Element.padding space16
                , Element.spacing space12
                ]
                children
            )
        ]


heroCard :
    Theme
    ->
        { header : Element msg
        , body : List (Element msg)
        , mediaHeader :
            Maybe
                { height : Int
                , backgroundAttrs : List (Element.Attribute msg)
                , fade : Maybe Theme
                , contentPadding : { top : Int, right : Int, bottom : Int, left : Int }
                }
        }
    -> Element msg
heroCard theme config =
    let
        headerElement : Element msg
        headerElement =
            case config.mediaHeader of
                Just media ->
                    Element.el
                        ([ Element.width Element.fill
                         , Element.height (Element.px media.height)
                         , Border.roundEach
                            { topLeft = radiusCard
                            , topRight = radiusCard
                            , bottomLeft = 0
                            , bottomRight = 0
                            }
                         , Element.clip
                         , testId "surface-header"
                         ]
                            ++ (case media.fade of
                                    Just fadeTheme ->
                                        [ Element.inFront (headerFade fadeTheme) ]

                                    Nothing ->
                                        []
                               )
                            ++ [ Element.inFront
                                    (Element.el
                                        [ Element.width Element.fill
                                        , Element.height Element.fill
                                        , Element.paddingEach media.contentPadding
                                        ]
                                        config.header
                                    )
                               ]
                            ++ media.backgroundAttrs
                        )
                        Element.none

                Nothing ->
                    config.header
    in
    surfaceShell theme
        [ headerElement
        , Element.column
            [ Element.width Element.fill
            , Element.paddingEach { top = 0, right = space16, bottom = space16, left = space16 }
            , Element.spacing space12
            , uiClass "ui-hero-card-body"
            ]
            config.body
        ]


{-| Media header scrim: fades the background image into the card surface so
overlaid content stays legible. Mode-aware, with the raw gradient stops kept
here rather than in page modules.
-}
headerFade : Theme -> Element msg
headerFade theme =
    let
        stop : Float -> Int -> String
        stop alpha position =
            toCssColor (withAlpha alpha theme.card)
                ++ " "
                ++ String.fromInt position
                ++ "%"

        gradient : String
        gradient =
            "linear-gradient(to bottom, "
                ++ String.join ", "
                    (case theme.mode of
                        Light ->
                            [ stop 0 0, stop 0 25, stop 0.48 85, stop 1 100 ]

                        Dark ->
                            [ stop 0.25 0, stop 0.55 45, stop 0.85 75, stop 1 100 ]
                    )
                ++ ")"
    in
    Element.el
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.htmlAttribute (Html.Attributes.style "background-image" gradient)
        ]
        Element.none


{-| Ringo's stage, and any square media well: a `plate` fill, centred content,
and a radius that steps from 20 to 28 at 120px wide.
-}
plate : Int -> Element msg -> Element msg
plate size content =
    Element.el
        [ Element.width (Element.px size)
        , Element.height (Element.px size)
        , Border.rounded
            (if size >= 120 then
                plateRadiusLarge

             else
                plateRadiusSmall
            )
        , Element.htmlAttribute (Html.Attributes.style "background-color" "var(--ui-plate)")
        , Element.htmlAttribute
            (Html.Attributes.style "box-shadow"
                ("inset 0 0 0 0.5px " ++ toCssColor plateStroke)
            )
        , uiClass
            (if size >= 120 then
                "ui-plate ui-plate-large"

             else
                "ui-plate ui-plate-small"
            )
        , testId "plate"
        ]
        (Element.el [ Element.centerX, Element.centerY ] content)


{-| One sub-block inside a `panel`: an optional plain-text title followed by
content. The title is unbanded; the panel is one flat surface.
-}
type alias PanelSection msg =
    { title : Maybe (Element msg), body : List (Element msg) }


{-| A titled region that gathers several sub-blocks under one surface.

Use this instead of stacking several `section` cards or leaving several `card`
blocks untitled: the panel gives the group one plain header, and its sections are
separated by hairlines so the reader sees one object with parts.

-}
panel :
    Theme
    ->
        { header : Maybe (Element msg)
        , sections : List (PanelSection msg)
        , footer : Maybe (Element msg)
        }
    -> Element msg
panel theme config =
    let
        sectionChildren : List (Element msg)
        sectionChildren =
            config.sections
                |> List.indexedMap
                    (\index sectionConfig ->
                        (if index == 0 then
                            []

                         else
                            [ hairline theme ]
                        )
                            ++ (sectionConfig.title
                                    |> Maybe.map List.singleton
                                    |> Maybe.withDefault []
                               )
                            ++ sectionConfig.body
                    )
                |> List.concat

        headerSlot : List (Element msg)
        headerSlot =
            config.header
                |> Maybe.map List.singleton
                |> Maybe.withDefault []

        bodySlot : List (Element msg)
        bodySlot =
            headerSlot
                ++ sectionChildren
                ++ (config.footer
                        |> Maybe.map (\footerEl -> [ hairline theme, footerEl ])
                        |> Maybe.withDefault []
                   )
    in
    if List.isEmpty bodySlot then
        surfaceShell theme []

    else
        surfaceShell theme
            [ stableColumn
                [ Element.width Element.fill, Element.padding space16, Element.spacing space12 ]
                bodySlot
            ]


{-| A single titled block on its own surface. Equivalent to a `panel` with one
untitled section, kept as the common case for one-block-per-page layouts.
-}
section :
    Theme
    ->
        { header : Maybe (Element msg)
        , body : List (Element msg)
        , footer : Maybe (Element msg)
        }
    -> Element msg
section theme config =
    panel theme
        { header = config.header
        , sections =
            if List.isEmpty config.body then
                []

            else
                [ { title = Nothing, body = config.body } ]
        , footer = config.footer
        }


sectionHeader :
    { title : Element msg
    , description : Maybe (Element msg)
    , trailing : Maybe (Element msg)
    }
    -> Element msg
sectionHeader config =
    Element.column [ Element.width Element.fill, Element.spacing space4 ]
        (Element.row
            [ Element.width Element.fill, Element.spacing space12 ]
            (Element.el [ Element.width Element.fill ] config.title
                :: (config.trailing
                        |> Maybe.map List.singleton
                        |> Maybe.withDefault []
                   )
            )
            :: (config.description |> Maybe.map List.singleton |> Maybe.withDefault [])
        )


formSection : Theme -> String -> List (Element msg) -> Element msg
formSection theme title content =
    section theme { header = Just (subsectionTitle theme title), body = content, footer = Nothing }


{-| A selectable row. The trailing slot stays inside the same press target, so
a decorative chevron or badge cannot create a dead click area. Use `staticRow`
when the trailing slot contains its own interactive control.
-}
listRow :
    { onSelect : msg
    , leading : List (Element msg)
    , title : Element msg
    , subtitle : List (Element msg)
    , trailing : List (Element msg)
    }
    -> Element msg
listRow config =
    Input.button
        [ Element.width Element.fill
        , testId "list-row"
        , uiClass "ui-motion ui-pressable"
        ]
        { onPress = Just config.onSelect
        , label =
            listRowContent []
                [ Element.row listRowLabelAttrs
                    (listRowLeading config.leading
                        ++ [ listRowText config.title config.subtitle ]
                    )
                , listRowTrailing config.trailing
                ]
        }


{-| A non-selectable companion to `listRow` for rows whose own actions live in
the trailing slot, such as API keys with a revoke button.
-}
staticRow :
    { leading : List (Element msg)
    , title : Element msg
    , subtitle : List (Element msg)
    , trailing : List (Element msg)
    }
    -> Element msg
staticRow config =
    listRowContent [ testId "list-row" ]
        [ Element.row listRowLabelAttrs
            (listRowLeading config.leading
                ++ [ listRowText config.title config.subtitle ]
            )
        , listRowTrailing config.trailing
        ]


{-| `wrappedRow` moves half of its spacing into child margins and cancels it with
an equal negative row margin, so its own padding is visually lost in this
elm-ui version. Put the regular row inset on an outer element instead. The inset
is vertical only: the card already pads the sides, so rows line up with the
card's header and hairlines.
-}
listRowInset : Int
listRowInset =
    space16


listRowContent : List (Element.Attribute msg) -> List (Element msg) -> Element msg
listRowContent extraAttrs children =
    Element.el
        ([ Element.width Element.fill, Element.paddingXY 0 listRowInset ] ++ extraAttrs)
        (Element.wrappedRow listRowAttrs children)


listRowAttrs : List (Element.Attribute msg)
listRowAttrs =
    [ Element.width Element.fill, Element.spacing space12 ]


listRowLabelAttrs : List (Element.Attribute msg)
listRowLabelAttrs =
    [ Element.width Element.fill, Element.spacing space12, minWidthZero ]


listRowText : Element msg -> List (Element msg) -> Element msg
listRowText title subtitle =
    Element.column
        [ Element.width Element.fill
        , Element.spacing space4
        , Element.alignTop
        , minWidthZero
        ]
        (title :: subtitle)


listRowTrailing : List (Element msg) -> Element msg
listRowTrailing trailing =
    if List.isEmpty trailing then
        Element.none

    else
        Element.row [ Element.paddingXY 0 space8, Element.spacing space12, Element.alignTop ]
            trailing


{-| No leading content means no slot, so a list without icons starts at the
card's edge. A list where only some rows have one passes `Element.none` for the
others, which keeps the slot and the shared text inset.
-}
listRowLeading : List (Element msg) -> List (Element msg)
listRowLeading leading =
    leading
        |> List.take 1
        |> List.map
            (Element.el
                [ Element.width (Element.shrink |> Element.minimum 12)
                , Element.alignTop

                -- Without this a 20px icon is squeezed into the 12px minimum.
                , Element.htmlAttribute (Html.Attributes.style "flex-shrink" "0")
                ]
            )


detailRow : Theme -> Language -> String -> Element msg -> Element msg
detailRow theme language label value =
    Element.row
        [ Element.width Element.fill
        , Element.spacing space4
        , minWidthZero
        , testId "detail-row"
        ]
        [ Element.el [ Font.color theme.text2, caption ]
            (Element.text (I18n.t language (TidUiDetailRowLabelSuffix label)))
        , Element.el [ Element.width Element.fill, minWidthZero ] value
        ]


{-| Compact color bar that stands in for a macro. It carries an accessible
label so the meaning is not conveyed by color alone.
-}
accentDotLabeled : { color : Element.Color, label : String } -> Element msg
accentDotLabeled config =
    Element.el
        [ Element.width (Element.px 4)
        , Element.height (Element.px 24)
        , Background.color config.color
        , Border.rounded radiusPill
        , Element.htmlAttribute (Html.Attributes.attribute "role" "img")
        , Region.description config.label
        , Element.htmlAttribute (Html.Attributes.attribute "title" config.label)
        ]
        Element.none


hairline : Theme -> Element msg
hairline theme =
    Element.el
        [ Element.width Element.fill
        , Element.height (Element.px 1)
        , Background.color theme.divider
        ]
        Element.none
