module Page.Diary.Settings exposing (view)

import Action exposing (Action(..))
import Core.SlotView exposing (SlotView)
import Core.SlotsEvent as SlotsEvent exposing (SlotsEvent)
import Core.SlotsView exposing (SlotsView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Problem as Problem


view : Env -> SlotsView -> Element (Action SlotsEvent)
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
                        [ slotsSection env page
                        , Feedback.maybeErrorBanner env.theme page.error
                        , saveButton env page
                        ]
               )
        )


slotsSection : Env -> SlotsView -> Element (Action SlotsEvent)
slotsSection env page =
    Surface.section env.theme
        { header =
            Just
                (Surface.sectionHeader
                    { title =
                        Typography.sectionTitle env.theme
                            (I18n.t env.language TidDiarySettingsMealSlotsTitle)
                    , description =
                        Just
                            (Typography.mutedParagraph env.theme
                                (I18n.t env.language TidDiarySettingsMealSlotsDescription)
                            )
                    , trailing = Nothing
                    }
                )
        , body = List.map (slotCheckbox env) page.slots
        , footer = Nothing
        }


saveButton : Env -> SlotsView -> Element (Action SlotsEvent)
saveButton env page =
    Button.textButtonWithAttributes env.device
        env.theme
        [ UiCommon.testId "action-primary" ]
        { tone = Button.Primary
        , width = Button.FullWidth
        , label =
            if page.saved then
                I18n.t env.language TidDiarySettingsSaved

            else
                I18n.t env.language TidDiarySettingsSave
        , onPress = Send SlotsEvent.Submit
        , submitState = Just (Button.submittingOrIdle page.busy)
        , submittingLabel = Just (I18n.t env.language TidCommonSaving)
        , trailing = Nothing
        }


header : Env -> Element msg
header env =
    UiPage.titledHeaderLink env
        { backHref = Route.routeToPath (Route.DiaryDay Nothing Nothing)
        , backTitle = I18n.t env.language TidNavBack
        , title = I18n.t env.language TidTitleDiarySettings
        , actions = []
        }


slotCheckbox : Env -> SlotView -> Element (Action SlotsEvent)
slotCheckbox env slot =
    UiInput.checkbox env.theme
        { label = slot.label
        , checked = slot.enabled
        , onChange = \_ -> Send (SlotsEvent.Toggle slot.slot)
        }


{-| The page body below `UiPage.pageContainer`. The caller owns the single
`Skeleton.busy` wrapper.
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
                    (Surface.sectionHeader
                        { title =
                            Skeleton.elLine env.theme
                                { size = Typography.sizeSectionTitle, width = Element.px 140 }
                        , description =
                            Just
                                (Typography.mutedParagraph env.theme
                                    (I18n.t env.language
                                        TidDiarySettingsMealSlotsDescription
                                    )
                                )
                        , trailing = Nothing
                        }
                    )
            , body =
                List.repeat 5 (Skeleton.checkboxRow env.theme)
            , footer = Nothing
            }
        , Skeleton.buttonWithAttributes env.theme
            [ UiCommon.testId "action-primary" ]
        ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
