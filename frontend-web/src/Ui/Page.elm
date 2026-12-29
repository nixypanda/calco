module Ui.Page exposing
    ( PageHeaderSubtitle(..)
    , externalLink
    , pageContainer
    , pageHeader
    , pageHeaderRaw
    , titledHeader
    , titledHeaderLink
    )

import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Html.Attributes
import Ui.Button as Button
import Ui.Common exposing (isSmall, minWidthZero, stableColumn, testId, uiClass)
import Ui.DesignTokens
    exposing
        ( minimumTargetSize
        , radiusPill
        , space12
        , space16
        , space2
        , space4
        , space8
        )
import Ui.Env exposing (Env)
import Ui.Icon as Icon
import Ui.Theme exposing (Theme)
import Ui.Typography exposing (body, pageTitle)


type PageHeaderSubtitle
    = SubtitleMeta { items : List String, separator : String }
    | SubtitleMetaLines { lines : List (List String), separator : String }


{-| Page content wrapper.

The `Ui.Workspace` shell already centers panes, caps their width, and applies
the responsive page gutter (16px on phones, 24px above). This only supplies the
vertical rhythm between blocks, so pages must not add their own padding here or
the gutter is applied twice.

-}
pageContainer : List (Element msg) -> Element msg
pageContainer children =
    stableColumn
        [ Element.centerX
        , Element.width (Element.fill |> Element.maximum 960)
        , Element.spacing space16
        , testId "page-container"
        ]
        children


{-| A link to a page outside the app, opened in a new tab. elm-ui adds
`rel="noopener noreferrer"`.
-}
externalLink : Theme -> { url : String, label : String } -> Element msg
externalLink theme config =
    Element.newTabLink
        [ Font.color theme.accentInk
        , Font.underline
        , body
        , Element.height (Element.px minimumTargetSize)
        ]
        { url = config.url
        , label = Element.el [ Element.centerY ] (Element.text config.label)
        }


pageHeader :
    Theme
    ->
        { leading : Maybe (Element msg)
        , title : Element msg
        , subtitle : Maybe PageHeaderSubtitle
        , actions : List (Element msg)
        }
    -> Element msg
pageHeader theme config =
    pageHeaderRaw
        { leading = config.leading
        , title = config.title
        , subtitle =
            case config.subtitle of
                Just subtitle ->
                    [ pageHeaderSubtitle theme subtitle ]

                Nothing ->
                    []
        , actions = config.actions
        }


{-| The shared header geometry with concrete subtitle elements. Page skeletons
pass measured line placeholders so their header cannot drift from the loaded
header: `pageHeader` maps `PageHeaderSubtitle` to real text and then calls this
function. The leading and actions slots are always rendered, even when empty, so
the title's x position stays stable.
-}
pageHeaderRaw :
    { leading : Maybe (Element msg)
    , title : Element msg
    , subtitle : List (Element msg)
    , actions : List (Element msg)
    }
    -> Element msg
pageHeaderRaw config =
    let
        leadingElement : Element msg
        leadingElement =
            case config.leading of
                Just el ->
                    el

                Nothing ->
                    Element.none

        titleColumn : Element msg
        titleColumn =
            Element.column [ Element.width Element.fill, Element.spacing space4, minWidthZero ]
                (config.title :: config.subtitle)

        actionsRow : Element msg
        actionsRow =
            if List.isEmpty config.actions then
                Element.none

            else
                Element.row [ Element.spacing space8 ] config.actions
    in
    Element.wrappedRow
        [ Element.width Element.fill
        , Element.spacing space12
        , minWidthZero
        , testId "page-header"
        ]
        [ leadingElement, titleColumn, actionsRow ]


{-| A page's own h1 header: an optional in-app back control, the title, and
trailing actions. Home screens pass no back control; detail pages pass one when
their page owns the navigation message.

On Phone the chrome bar already carries the page name as the single h1, so
this header keeps only the back control (and would keep an eyebrow) instead of
repeating the title.

-}
titledHeader :
    Env
    ->
        { back : Maybe { title : String, onPress : msg }
        , title : String
        , actions : List (Element msg)
        }
    -> Element msg
titledHeader env config =
    let
        backButton : Maybe (Element msg)
        backButton =
            config.back
                |> Maybe.map
                    (\back ->
                        Button.iconButton env.device
                            env.theme
                            { icon = Icon.ChevronLeft
                            , title = back.title
                            , onPress = Just back.onPress
                            , tone = Button.Primary
                            }
                    )
    in
    if isSmall env.device then
        phoneBackRow backButton

    else
        pageHeader env.theme
            { leading = backButton
            , title = pageTitle env.theme config.title
            , subtitle = Nothing
            , actions = config.actions
            }


{-| The Phone header slot: the top bar owns the page name, so only the back
control remains. A page without a back control renders no header at all.
-}
phoneBackRow : Maybe (Element msg) -> Element msg
phoneBackRow maybeBack =
    case maybeBack of
        Just back ->
            Element.row [ Element.width Element.fill, Element.spacing space8 ] [ back ]

        Nothing ->
            Element.none


{-| `titledHeader` with a route link instead of a message-based back control.
Used by pages whose `OutMsg` navigation is wired in `Page.elm`, outside the
files this sweep may edit. The link keeps the 44px icon-button shape.
-}
titledHeaderLink :
    Env
    ->
        { backHref : String
        , backTitle : String
        , title : String
        , actions : List (Element msg)
        }
    -> Element msg
titledHeaderLink env config =
    let
        backLink : Element msg
        backLink =
            Element.link
                [ Element.width (Element.px 44)
                , Element.height (Element.px 44)
                , Background.color env.theme.card
                , Border.rounded radiusPill
                , Border.width 1
                , Border.color env.theme.divider
                , uiClass "ui-motion ui-pressable"
                , testId "page-back"
                , Element.htmlAttribute
                    (Html.Attributes.attribute "aria-label" config.backTitle)
                ]
                { url = config.backHref
                , label =
                    Element.el [ Element.centerX, Element.centerY ]
                        (Icon.view
                            { icon = Icon.ChevronLeft
                            , size = 20
                            , color = env.theme.text
                            }
                        )
                }
    in
    if isSmall env.device then
        phoneBackRow (Just backLink)

    else
        pageHeader env.theme
            { leading = Just backLink
            , title = pageTitle env.theme config.title
            , subtitle = Nothing
            , actions = config.actions
            }


pageHeaderSubtitle : Theme -> PageHeaderSubtitle -> Element msg
pageHeaderSubtitle theme subtitle =
    case subtitle of
        SubtitleMeta meta ->
            Element.paragraph
                [ Font.color theme.muted, body, Element.width Element.fill, minWidthZero ]
                (separatedInline meta)

        SubtitleMetaLines meta ->
            Element.column [ Element.width Element.fill, Element.spacing space2, minWidthZero ]
                (List.map
                    (\items ->
                        Element.paragraph
                            [ Font.color theme.muted
                            , body
                            , Element.width Element.fill
                            , minWidthZero
                            ]
                            (separatedInline { items = items, separator = meta.separator })
                    )
                    meta.lines
                )


separatedInline : { items : List String, separator : String } -> List (Element msg)
separatedInline meta =
    meta.items |> List.map Element.text |> List.intersperse (Element.text meta.separator)
