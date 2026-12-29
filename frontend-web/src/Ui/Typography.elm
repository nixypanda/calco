module Ui.Typography exposing
    ( body
    , buttonLabel
    , caption
    , decimalNumber
    , eyebrow
    , fontFamily
    , heroNumeral
    , maybeMutedParagraph
    , mutedBodyParagraph
    , mutedCaption
    , mutedCaptionParagraph
    , mutedParagraph
    , numeral
    , pageTitle
    , screenTitle
    , secondaryNumeral
    , secondaryPageTitle
    , sectionTitle
    , sizeBody
    , sizeButton
    , sizeCaption
    , sizeCardTitle
    , sizeEyebrow
    , sizeHeroNumeral
    , sizePageTitle
    , sizeSecondary
    , sizeSecondaryNumeral
    , sizeSectionTitle
    , subsectionTitle
    , tableHeader
    , truncatedHeader
    , truncatedListItemTitle
    , wrappedListItemTitle
    )

import Element exposing (Element)
import Element.Font as Font
import Element.Region as Region
import Html.Attributes
import Ui.Common exposing (minWidthZero, uiClass)
import Ui.Theme exposing (Theme)


{-| The family text stack: the platform's own UI face, with no bundled or
remote font.
-}
fontFamily : Element.Attribute msg
fontFamily =
    Font.family
        [ Font.typeface "-apple-system"
        , Font.typeface "BlinkMacSystemFont"
        , Font.typeface "SF Pro Text"
        , Font.typeface "Segoe UI"
        , Font.typeface "system-ui"
        , Font.sansSerif
        ]



-- Type sizes (design-spec §4)


sizePageTitle : Int
sizePageTitle =
    34


sizeSectionTitle : Int
sizeSectionTitle =
    22


sizeCardTitle : Int
sizeCardTitle =
    18


sizeBody : Int
sizeBody =
    16


sizeSecondary : Int
sizeSecondary =
    14


sizeCaption : Int
sizeCaption =
    13


sizeEyebrow : Int
sizeEyebrow =
    12


sizeButton : Int
sizeButton =
    15


sizeHeroNumeral : Int
sizeHeroNumeral =
    52


sizeSecondaryNumeral : Int
sizeSecondaryNumeral =
    28


body : Element.Attribute msg
body =
    Font.size sizeBody


caption : Element.Attribute msg
caption =
    Font.size sizeCaption


buttonLabel : List (Element.Attribute msg)
buttonLabel =
    [ Font.size sizeButton, Font.semiBold ]



-- Numerals


{-| Rounded, fixed-width digits at an arbitrary size. The `ui-numeral` class
carries the rounded family and `tabular-nums`; the size stays a parameter.
-}
numeral : Int -> List (Element.Attribute msg)
numeral size =
    [ Font.size size, Font.variant Font.tabularNumbers, uiClass "ui-numeral" ]


heroNumeral : Theme -> String -> Element msg
heroNumeral theme value =
    Element.el
        (numeral sizeHeroNumeral
            ++ [ Font.bold
               , Font.color theme.text
               ]
        )
        (Element.text value)


secondaryNumeral : Theme -> String -> Element msg
secondaryNumeral theme value =
    Element.el
        (numeral sizeSecondaryNumeral
            ++ [ Font.bold
               , Font.color theme.text
               ]
        )
        (Element.text value)


{-| The small uppercase label above a metric or a page title.
-}
eyebrow : Theme -> String -> Element msg
eyebrow theme label =
    Element.el
        [ Font.size sizeEyebrow
        , Font.semiBold
        , Font.color theme.muted
        , uiClass "ui-eyebrow"
        ]
        (Element.text label)


decimalNumber : String -> Element msg
decimalNumber value =
    Element.el (numeral sizeBody ++ [ Font.alignRight ]) (Element.text value)



-- Titles


pageTitle : Theme -> String -> Element msg
pageTitle theme label =
    Element.el
        [ Font.size sizePageTitle
        , Font.bold
        , Font.letterSpacing -0.68
        , Font.color theme.text
        , Region.heading 1
        ]
        (Element.text label)


{-| The page-title look at heading level 2. Phone pages use it when the
chrome bar already provides the page's h1.
-}
secondaryPageTitle : Theme -> String -> Element msg
secondaryPageTitle theme label =
    Element.el
        [ Font.size sizePageTitle
        , Font.bold
        , Font.letterSpacing -0.68
        , Font.color theme.text
        , Region.heading 2
        ]
        (Element.text label)


{-| Screen title in the top app bar. Emits the page's h1 while keeping the
compact bar size.
-}
screenTitle : Theme -> String -> Element msg
screenTitle theme label =
    Element.el
        [ Font.size sizeCardTitle, Font.bold, Font.color theme.text, Region.heading 1 ]
        (Element.text label)


sectionTitle : Theme -> String -> Element msg
sectionTitle theme label =
    Element.el
        [ Font.size sizeSectionTitle, Font.bold, Font.color theme.text, Region.heading 2 ]
        (Element.text label)


subsectionTitle : Theme -> String -> Element msg
subsectionTitle theme label =
    Element.el
        [ Font.size sizeCardTitle, Font.semiBold, Font.color theme.text, Region.heading 3 ]
        (Element.text label)


listItemTitle : Theme -> Element msg -> Element msg
listItemTitle theme child =
    Element.el [ body, Font.bold, Font.color theme.text ] child


truncatedListItemTitle : Theme -> String -> Element msg
truncatedListItemTitle theme name =
    Element.el [ Element.width Element.fill ]
        (listItemTitle theme
            (Element.el
                [ Element.width Element.fill, Element.clip, uiClass "ui-text-ellipsis" ]
                (Element.text name)
            )
        )


wrappedListItemTitle : Theme -> String -> Element msg
wrappedListItemTitle theme name =
    listItemTitle theme
        (Element.paragraph [ Element.width Element.fill, minWidthZero, breakLongWords ]
            [ Element.text name ]
        )


breakLongWords : Element.Attribute msg
breakLongWords =
    Element.htmlAttribute (Html.Attributes.style "overflow-wrap" "anywhere")


mutedCaption : Theme -> String -> Element msg
mutedCaption theme label =
    Element.el [ caption, Font.color theme.muted ] (Element.text label)


mutedCaptionParagraph : Theme -> String -> Element msg
mutedCaptionParagraph theme label =
    Element.paragraph
        [ caption, Font.color theme.muted, Element.width Element.fill, minWidthZero ]
        [ Element.text label ]


tableHeader : Theme -> String -> Element msg
tableHeader theme label =
    Element.el [ body, Font.bold, Font.color theme.muted ] (Element.text label)


truncatedHeader : Theme -> String -> Element msg
truncatedHeader theme heading =
    Element.paragraph
        [ Font.size sizeSectionTitle
        , Font.bold
        , Font.color theme.text
        , Region.heading 2
        , Element.width Element.fill
        , minWidthZero
        ]
        [ Element.text heading ]


mutedBodyParagraph : Theme -> String -> Element msg
mutedBodyParagraph theme label =
    Element.paragraph [ Font.color theme.muted, body, Element.width Element.fill, minWidthZero ]
        [ Element.text label ]


mutedParagraph : Theme -> String -> Element msg
mutedParagraph theme label =
    Element.paragraph [ Font.color theme.muted, body ] [ Element.text label ]


maybeMutedParagraph : Theme -> Maybe String -> Element msg
maybeMutedParagraph theme maybeText =
    case maybeText of
        Just label ->
            mutedParagraph theme label

        Nothing ->
            Element.none
