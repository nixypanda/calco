module Page.Users.Dashboard exposing (contentView)

import Action exposing (Action(..))
import Core.Status as Status
import Core.UserView exposing (UserView)
import Core.UsersEvent as UsersEvent exposing (UsersEvent)
import Core.UsersView exposing (UsersView)
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Chip as Chip
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.Problem as Problem
import View.User


contentView : Env -> UsersView -> Element (Action UsersEvent)
contentView env page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ UiPage.titledHeader env
            { back = Nothing
            , title = I18n.t env.language TidTitleAdmin
            , actions = []
            }
        , bodyView env page
        ]


bodyView : Env -> UsersView -> Element (Action UsersEvent)
bodyView env page =
    case page.status of
        Status.Ready ->
            Surface.section env.theme
                { header =
                    Just
                        (Typography.sectionTitle env.theme
                            (I18n.t env.language TidUsersSectionTitle)
                        )
                , body =
                    List.map
                        (\user ->
                            userListRow env.theme
                                { user = user, onSelect = Send << UsersEvent.Open }
                        )
                        page.users
                , footer =
                    Just
                        (Element.el
                            [ Element.width Element.fill, UiCommon.testId "list-footer" ]
                            (Button.textButton env.device
                                env.theme
                                { tone = Button.Ghost
                                , width = Button.FullWidth
                                , label = I18n.t env.language TidUsersCreateUser
                                , onPress = Send UsersEvent.Create
                                , submitState = Nothing
                                , submittingLabel = Nothing
                                , trailing = Nothing
                                }
                            )
                        )
                }

        Status.Loading ->
            Skeleton.busy
                { label = I18n.t env.language TidCommonLoading }
                [ skeletonView env ]

        Status.Failed problem ->
            Problem.retry env problem


userListRow : Theme -> { user : UserView, onSelect : String -> msg } -> Element msg
userListRow theme config =
    Surface.listRow
        { onSelect = config.onSelect config.user.id
        , leading = []
        , title = Typography.wrappedListItemTitle theme config.user.username
        , subtitle = [ Typography.mutedBodyParagraph theme config.user.displayName ]
        , trailing = [ Chip.statusBadge theme (View.User.status config.user) ]
        }


{-| The admin list body. The caller owns the single `Skeleton.busy` wrapper so
the page view and `Page.bootstrapView` cannot nest status regions.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Surface.section env.theme
        { header =
            Just
                (Skeleton.elLine env.theme
                    { size = Typography.sizeSectionTitle, width = Element.px 120 }
                )
        , body =
            List.map (\_ -> userRowSkeleton env) (List.range 1 3)
        , footer =
            Just
                (Element.el
                    [ Element.width Element.fill, UiCommon.testId "list-footer" ]
                    (Skeleton.button env.theme)
                )
        }


userRowSkeleton : Env -> Element msg
userRowSkeleton env =
    Skeleton.row
        { leading = []
        , -- The loaded username and display name are single-line 16px
          -- paragraphs; each measured line box is 17px.
          title =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
            ]
        , trailing = [ Skeleton.badge env.theme ]
        }
