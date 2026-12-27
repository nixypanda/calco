module View.BarcodeScanner exposing (preview)

{-| The live camera picture the JavaScript barcode scanner draws into. Show only
one at a time: the scanner finds the video by its id.
-}

import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Html exposing (Html)
import Html.Attributes
import Ui.DesignTokens as DesignTokens
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography


preview : Theme -> String -> Element msg
preview theme caption =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Element.padding DesignTokens.space8
        , Background.color theme.card
        , Border.width 1
        , Border.color theme.divider
        , Border.rounded DesignTokens.radiusCard
        ]
        [ Element.el
            [ Element.width Element.fill
            , Element.height (Element.px 380)
            , Border.rounded DesignTokens.radiusCard
            , Element.clip
            , Background.color theme.mediaBackdrop
            , Element.inFront (guide theme)
            ]
            (Element.html video)
        , Typography.mutedCaptionParagraph theme caption
        ]


guide : Theme -> Element msg
guide theme =
    Element.el
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.paddingXY DesignTokens.space16 0
        ]
        (Element.el
            [ Element.centerY
            , Element.width Element.fill
            , Element.height (Element.px 96)
            , Border.rounded DesignTokens.radiusControl
            , Border.color theme.accent
            , Border.widthEach { top = 2, right = 0, bottom = 2, left = 0 }
            ]
            Element.none
        )


video : Html msg
video =
    Html.video
        [ Html.Attributes.id videoId
        , Html.Attributes.attribute "autoplay" ""
        , Html.Attributes.attribute "playsinline" ""
        , Html.Attributes.attribute "muted" ""
        , Html.Attributes.style "display" "block"
        , Html.Attributes.style "width" "100%"
        , Html.Attributes.style "height" "100%"
        , Html.Attributes.style "object-fit" "contain"
        ]
        []


videoId : String
videoId =
    "calco-barcode-scanner-video"
