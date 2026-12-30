module Page.Settings.ApiKeys exposing (modalView, view)

import Action exposing (Action(..))
import Core.KeyView exposing (KeyView)
import Core.KeysEvent as KeysEvent exposing (KeysEvent)
import Core.KeysView exposing (KeysView)
import Core.Status as Status
import Data.Route exposing (Route(..))
import Element exposing (Element)
import Element.Region as Region
import I18n
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Chip as Chip
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.DeleteModal
import View.Problem as Problem


view : Env -> KeysView -> Element (Action KeysEvent)
view env page =
    UiPage.pageContainer
        (header env
            :: (case page.status of
                    Status.Loading ->
                        [ Skeleton.busy
                            { label = I18n.t env.language TidCommonLoading }
                            [ skeletonView env ]
                        ]

                    Status.Failed problem ->
                        [ Problem.retry env problem ]

                    Status.Ready ->
                        [ Element.el
                            [ Element.width Element.fill
                            , UiCommon.testId "api-keys-description"
                            ]
                            (Typography.mutedBodyParagraph env.theme
                                (I18n.t env.language TidApiKeysDescription)
                            )
                        , keysSection env page
                        ]
               )
        )


header : Env -> Element (Action event)
header env =
    UiPage.titledHeader env
        { back =
            Just
                { title = I18n.t env.language TidNavBack
                , onPress = Open Settings
                }
        , title = I18n.t env.language TidTitleApiKeys
        , actions = []
        }


keysSection : Env -> KeysView -> Element (Action KeysEvent)
keysSection env page =
    Surface.section env.theme
        { header =
            Just
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidApiKeysCreate
                    , onPress = Send KeysEvent.Create
                    , submitState = Nothing
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                )
        , body =
            if List.isEmpty page.keys then
                [ Feedback.emptyState env.theme (I18n.t env.language TidApiKeysEmpty) ]

            else
                List.intersperse (Surface.hairline env.theme) (List.map (keyRow env) page.keys)
        , footer = Nothing
        }


keyRow : Env -> KeyView -> Element (Action KeysEvent)
keyRow env key =
    keyRowFrame env
        { rootAttrs = []
        , title = Typography.wrappedListItemTitle env.theme key.name
        , subtitle =
            [ Typography.mutedBodyParagraph env.theme
                key.hint
            , Typography.mutedCaptionParagraph env.theme
                (Text.dotSeparated [ Just key.created, Just key.lastUsed, Just key.expires ])
            ]
        , trailing =
            [ Chip.badge env.theme key.scope
            , Button.textButtonWithAttributes env.device
                env.theme
                [ Region.description (I18n.t env.language (TidApiKeysRevokeNamed key.name)) ]
                { tone = Button.DestructiveGhost
                , width = Button.ContentWidth
                , label = I18n.t env.language TidApiKeysRevoke
                , onPress = Send (KeysEvent.Revoke key.id)
                , submitState = Nothing
                , submittingLabel = Nothing
                , trailing = Nothing
                }
            ]
        }


{-| Phone rows stack the badge/revoke actions below the text so the text keeps
the full width and the row geometry matches the skeleton. Wider screens keep
the inline `Surface.staticRow` layout.
-}
keyRowFrame :
    Env
    ->
        { rootAttrs : List (Element.Attribute msg)
        , title : Element msg
        , subtitle : List (Element msg)
        , trailing : List (Element msg)
        }
    -> Element msg
keyRowFrame env config =
    Element.el
        (Element.width Element.fill :: config.rootAttrs)
        (if UiCommon.isSmall env.device then
            Element.column
                [ Element.width Element.fill
                , Element.padding DesignTokens.space16
                , Element.spacing DesignTokens.space12
                , UiCommon.testId "list-row"
                ]
                [ Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space4
                    , UiCommon.minWidthZero
                    , Element.alignTop
                    ]
                    (config.title :: config.subtitle)
                , Element.row
                    [ Element.padding DesignTokens.space8
                    , Element.spacing DesignTokens.space12
                    , Element.alignTop
                    ]
                    config.trailing
                ]

         else
            Surface.staticRow
                { leading = []
                , title = config.title
                , subtitle = config.subtitle
                , trailing = config.trailing
                }
        )


modalView : Env -> KeysView -> Maybe (Element (Action KeysEvent))
modalView env page =
    page.confirmText
        |> Maybe.map
            (\description ->
                View.DeleteModal.confirmModalView env
                    { title = I18n.t env.language TidApiKeysRevokeTitle
                    , description = description
                    , confirmLabel = I18n.t env.language TidApiKeysConfirmRevoke
                    , pendingLabel = I18n.t env.language TidApiKeysRevoking
                    , onCancel = Send KeysEvent.CancelRevoke
                    , onConfirm = Send KeysEvent.ConfirmRevoke
                    }
                    { pending = page.revoking, error = page.error }
            )


{-| The page body below `UiPage.pageContainer`. The caller owns the single
`Skeleton.busy` wrapper.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Element.el
            [ Element.width Element.fill
            , UiCommon.testId "api-keys-description"
            ]
            (Typography.mutedBodyParagraph env.theme
                (I18n.t env.language TidApiKeysDescription)
            )
        , Surface.section env.theme
            { header = Just (Skeleton.button env.theme)
            , body =
                List.intersperse (Surface.hairline env.theme)
                    (List.map (\_ -> keyRowSkeleton env) (List.range 1 3))
            , footer = Nothing
            }
        ]


{-| A key row: a 17px title, a body 17px hint plus a 13px meta line, and the
scope badge with the 44px revoke action.
-}
keyRowSkeleton : Env -> Element msg
keyRowSkeleton env =
    keyRowFrame env
        { rootAttrs = [ UiCommon.skeletonRegion ]
        , title =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
            , keyMetaSkeleton env
            ]
        , trailing =
            [ Skeleton.badge env.theme
            , Skeleton.barCustom env.theme
                { width = Element.px 80, height = 48 }
            ]
        }


{-| Two wrapped caption lines measure 32px together.
-}
wrappedMetaLineHeight : Int
wrappedMetaLineHeight =
    16


{-| The en-US meta line wraps to two lines at Phone width. On wider screens it
stays one line. The meta copy is data/locale-derived, so longer variants remain
variable below the first-row anchor.
-}
keyMetaSkeleton : Env -> Element msg
keyMetaSkeleton env =
    if UiCommon.isSmall env.device then
        Element.column
            [ Element.width Element.fill
            , Element.spacing 0
            ]
            (List.repeat 2
                (Skeleton.elLine env.theme
                    { size = wrappedMetaLineHeight, width = Element.fill }
                )
            )

    else
        Skeleton.elLine env.theme { size = Typography.sizeCaption, width = Element.fill }
