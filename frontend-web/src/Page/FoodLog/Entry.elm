module Page.FoodLog.Entry exposing (modalView, view)

import Action exposing (Action(..))
import Component.FoodLogForm as FoodLogForm
import Core.FormView exposing (FormView)
import Core.LogEntryEvent as LogEntryEvent exposing (LogEntryEvent)
import Core.LogEntryView exposing (LogEntryView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import I18n
import Lib.Date as LocalDate
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.DeleteModal as DeleteModal
import View.EditConflict as EditConflict
import View.Nutrients as Nutrients
import View.Problem as Problem


view : Env -> Maybe String -> LogEntryView -> Element (Action LogEntryEvent)
view env menu page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ UiPage.titledHeaderLink env
            { backHref = Route.routeToPath (Route.DiaryDay Nothing Nothing)
            , backTitle = I18n.t env.language TidNavBack
            , title = I18n.t env.language TidTitleEditLog
            , actions = []
            }
        , case ( page.status, page.form ) of
            ( Status.Failed problem, _ ) ->
                Problem.retry env problem

            ( Status.Ready, Just form ) ->
                loadedView env menu page form

            _ ->
                Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]
        ]


modalView : Env -> LogEntryView -> Maybe (Element (Action LogEntryEvent))
modalView env page =
    if page.confirmingDelete || page.deleting then
        Just
            (DeleteModal.confirmModalView env
                { title = I18n.t env.language TidFoodLogDeleteConfirmTitle
                , description = I18n.t env.language TidFoodLogDeleteConfirmDescription
                , confirmLabel = I18n.t env.language TidCustomFoodConfirmDelete
                , pendingLabel = I18n.t env.language TidCustomFoodDeleting
                , onCancel = Send LogEntryEvent.CancelDelete
                , onConfirm = Send LogEntryEvent.ConfirmDelete
                }
                { pending = page.deleting, error = Nothing }
            )

    else
        Nothing


loadedView : Env -> Maybe String -> LogEntryView -> FormView -> Element (Action LogEntryEvent)
loadedView env menu page form =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ itemHeaderElement env page
        , Surface.section env.theme
            { header = Nothing
            , body =
                List.map (Element.map (Action.map LogEntryEvent.Form))
                    (FoodLogForm.fields env menu form)
            , footer = Nothing
            }
        , page.nutrition
            |> Maybe.map (Nutrients.compositionCard env)
            |> Maybe.withDefault (Nutrients.unavailableCard env)
        , EditConflict.reloadButton env page.conflict (Send LogEntryEvent.Reload)
        , saveButton env page form
        , page.nutrition
            |> Maybe.map (Nutrients.otherNutrientsCard env)
            |> Maybe.withDefault Element.none
        , Button.bottomActionButtons env.device
            env.theme
            [ { label = I18n.t env.language TidFoodLogDelete
              , onPress = Send LogEntryEvent.Delete
              , tone = Button.Destructive
              }
            ]
        ]


saveButton : Env -> LogEntryView -> FormView -> Element (Action LogEntryEvent)
saveButton env page form =
    Button.textButtonWithAttributes env.device
        env.theme
        [ UiCommon.testId "action-primary" ]
        { tone = Button.Primary
        , width = Button.FullWidth
        , label = I18n.t env.language TidCommonSave
        , onPress = Send LogEntryEvent.Submit
        , submitState =
            Just
                (if form.busy && not page.deleting then
                    Button.Submitting

                 else if page.changed then
                    Button.Idle

                 else
                    Button.Disabled
                )
        , submittingLabel = Just (I18n.t env.language TidCommonSaving)
        , trailing = Nothing
        }


itemHeaderElement : Env -> LogEntryView -> Element msg
itemHeaderElement env page =
    UiPage.pageHeader env.theme
        { leading = Just (Nutrients.macroDot env page.dominant)
        , title = Typography.truncatedHeader env.theme page.name
        , subtitle = Just (metaSubtitle env page)
        , actions = []
        }


{-| On a phone a brand is its own line above the date.
-}
metaSubtitle : Env -> LogEntryView -> UiPage.PageHeaderSubtitle
metaSubtitle env page =
    let
        loggedMeta : String
        loggedMeta =
            I18n.t env.language
                (TidFoodLogLogged (LocalDate.displayTimestamp env.language page.date))

        brandMeta : List String
        brandMeta =
            [ page.brand ] |> List.filterMap identity
    in
    if UiCommon.isSmall env.device then
        UiPage.SubtitleMetaLines
            { lines =
                [ brandMeta, [ loggedMeta ] ] |> List.filter (not << List.isEmpty)
            , separator = " ⋅ "
            }

    else
        UiPage.SubtitleMeta { items = brandMeta ++ [ loggedMeta ], separator = " ⋅ " }


{-| Two header lines on a phone, as for a log with a brand: whether there is one
is not known yet.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , panelHeaderSkeleton env
        , Surface.section env.theme
            { header = Nothing, body = FoodLogForm.fieldSkeletons env.theme, footer = Nothing }
        , Nutrients.compositionSkeletonCard env
        , Skeleton.button env.theme
        , Skeleton.bottomActions env.theme { count = 1 }
        ]


panelHeaderSkeleton : Env -> Element msg
panelHeaderSkeleton env =
    Skeleton.pageHeader
        { leading = Just (Skeleton.dot env.theme)
        , title =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeSectionTitle
                , width = Element.fill
                }
        , subtitle = subtitlePlaceholders env
        , actions = []
        }


subtitlePlaceholders : Env -> List (Element msg)
subtitlePlaceholders env =
    let
        line : Element msg
        line =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
    in
    if UiCommon.isSmall env.device then
        [ Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space2 ]
            [ line, line ]
        ]

    else
        [ line ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
