module Page.Users.EditUser exposing (modalView, view)

import Action exposing (Action(..))
import Core.EditUserEvent as EditUserEvent exposing (EditUserEvent)
import Core.EditUserView exposing (EditUserView)
import Core.Status as Status
import Core.UserAction as UserAction
import Core.UserView exposing (UserView)
import Data.Route as Route
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Chip as Chip
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.DeleteModal
import View.Problem as Problem
import View.User


view : Env -> EditUserView -> Element (Action EditUserEvent)
view env page =
    case ( page.status, page.user ) of
        ( Status.Ready, Just user ) ->
            UiPage.pageContainer
                (header env
                    :: Feedback.maybeErrorBanner env.theme page.error
                    :: userCard env page user
                    :: accountActionView env page user
                )

        ( Status.Failed problem, _ ) ->
            UiPage.pageContainer
                [ header env
                , Problem.retry env
                    { problem
                        | message = I18n.t env.language (TidUsersLoadFailed problem.message)
                    }
                ]

        _ ->
            UiPage.pageContainer
                [ header env
                , Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]
                ]


modalView : Env -> EditUserView -> Maybe (Element (Action EditUserEvent))
modalView env page =
    if page.confirmingDisable || page.busy == Just UserAction.Disable then
        Just (disableConfirmModal env { pending = page.busy == Just UserAction.Disable })

    else
        Nothing


disableConfirmModal : Env -> { pending : Bool } -> Element (Action EditUserEvent)
disableConfirmModal env state =
    View.DeleteModal.confirmModalView env
        { title = I18n.t env.language TidUsersDisableConfirmTitle
        , description = I18n.t env.language TidUsersDisableConfirmDescription
        , confirmLabel = I18n.t env.language TidUsersDisableUser
        , pendingLabel = I18n.t env.language TidUsersDisabling
        , onCancel = Send EditUserEvent.CancelDisable
        , onConfirm = Send EditUserEvent.ConfirmDisable
        }
        { pending = state.pending, error = Nothing }


header : Env -> Element msg
header env =
    UiPage.titledHeaderLink env
        { backHref = Route.routeToPath Route.AdminDashboard
        , backTitle = I18n.t env.language TidNavBack
        , title = I18n.t env.language TidTitleEditUser
        , actions = []
        }


{-| The page body below `UiPage.pageContainer`, mirroring `userCard` plus
`accountActionView`. The caller owns the single `Skeleton.busy` wrapper.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , Surface.section env.theme
            { header =
                Just
                    (Element.column
                        [ Element.width Element.fill
                        , Element.spacing DesignTokens.space4
                        ]
                        [ Skeleton.elLine env.theme
                            { size = Typography.sizeSectionTitle, width = Element.fill }
                        , -- The loaded username is a one-line paragraph; its measured
                          -- line box is 17px for the 16px body size in this app.
                          Skeleton.elLine env.theme
                            { size = Skeleton.lineBox Typography.sizeBody, width = Element.fill }
                        ]
                    )
            , body =
                [ detailRowSkeleton env.theme
                    { labelWidth = Element.px 56
                    , value =
                        Skeleton.barCustom env.theme
                            { width = Element.px 64, height = 21 }
                    }
                , detailRowSkeleton env.theme
                    { labelWidth = Element.px 64
                    , value =
                        Skeleton.elLine env.theme
                            { size = Typography.sizeCaption, width = Element.px 120 }
                    }
                , Surface.hairline env.theme
                , Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space8
                    ]
                    [ Skeleton.elLine env.theme
                        { size = Skeleton.lineBox Typography.sizeBody, width = Element.fill }
                    , Skeleton.field env.theme
                        { labelWidth = Element.px 80 }
                    , Skeleton.button env.theme
                    ]
                ]
            , footer = Nothing
            }
        , Skeleton.bottomActions env.theme { count = 1 }
        ]


detailRowSkeleton : Theme -> { labelWidth : Element.Length, value : Element msg } -> Element msg
detailRowSkeleton theme config =
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space4
        , UiCommon.testId "detail-row"
        ]
        [ Skeleton.elLine theme { size = Typography.sizeCaption, width = config.labelWidth }
        , Element.el [ Element.width Element.fill ] config.value
        ]


userCard : Env -> EditUserView -> UserView -> Element (Action EditUserEvent)
userCard env page user =
    Surface.section env.theme
        { header =
            Just
                (Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ Typography.truncatedHeader env.theme user.displayName
                    , Typography.mutedParagraph env.theme user.username
                    ]
                )
        , body =
            [ Surface.detailRow env.theme
                env.language
                (I18n.t env.language TidCommonStatus)
                (Chip.statusBadge env.theme (View.User.status user))
            , Surface.detailRow env.theme
                env.language
                (I18n.t env.language TidCommonCreated)
                (Element.el [ Typography.caption ]
                    (Element.text user.created)
                )
            , Surface.hairline env.theme
            , Element.column [ Element.spacing DesignTokens.space8, Element.width Element.fill ]
                [ Typography.wrappedListItemTitle env.theme
                    (I18n.t env.language TidUsersResetPassword)
                , UiInput.passwordInput env.theme
                    { label = I18n.t env.language TidUsersNewPassword
                    , value = page.password
                    , onChange = Send << EditUserEvent.Password
                    }
                , Button.textButton env.device
                    env.theme
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label =
                        if page.busy == Just UserAction.ResetPassword then
                            I18n.t env.language TidUsersResetting

                        else
                            I18n.t env.language TidUsersResetPassword
                    , onPress = Send EditUserEvent.ResetPassword
                    , submitState = Nothing
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                ]
            ]
        , footer = Nothing
        }


accountActionView :
    Env
    -> EditUserView
    -> UserView
    -> List (Element (Action EditUserEvent))
accountActionView env page user =
    if user.isAdmin then
        []

    else
        [ Button.bottomActionButtons env.device
            env.theme
            [ if user.isActive then
                { label =
                    if page.busy == Just UserAction.Disable then
                        I18n.t env.language TidUsersDisabling

                    else
                        I18n.t env.language TidUsersDisableUser
                , onPress = Send EditUserEvent.Disable
                , tone = Button.Destructive
                }

              else
                { label =
                    if page.busy == Just UserAction.Enable then
                        I18n.t env.language TidUsersEnabling

                    else
                        I18n.t env.language TidUsersEnableUser
                , onPress = Send EditUserEvent.Enable
                , tone = Button.Primary
                }
            ]
        ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
