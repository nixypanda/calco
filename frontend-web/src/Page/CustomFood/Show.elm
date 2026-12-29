module Page.CustomFood.Show exposing (modalView, view)

import Action exposing (Action(..))
import Core.CustomFoodEvent as CustomFoodEvent exposing (CustomFoodEvent)
import Core.CustomFoodView exposing (CustomFoodView)
import Core.NutritionView exposing (NutritionView)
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
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.DeleteModal as DeleteModal
import View.Nutrients as Nutrients
import View.Problem as Problem
import View.Product as Product


view : Env -> CustomFoodView -> Element (Action CustomFoodEvent)
view env page =
    UiPage.pageContainer
        [ UiPage.titledHeader env
            { back =
                Just
                    { title = I18n.t env.language TidNavBack
                    , onPress = Open Route.CustomFoodList
                    }
            , title = I18n.t env.language TidTitleFood
            , actions = []
            }
        , case ( page.status, page.nutrition ) of
            ( Status.Failed problem, _ ) ->
                Problem.retry env problem

            ( Status.Ready, Just nutrition ) ->
                loadedView env page nutrition

            _ ->
                Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]
        ]


modalView : Env -> CustomFoodView -> Maybe (Element (Action CustomFoodEvent))
modalView env page =
    if page.confirmingDelete || page.deleting then
        Just
            (DeleteModal.confirmModalView env
                { title = I18n.t env.language TidCustomFoodDeleteConfirmTitle
                , description = I18n.t env.language TidCustomFoodDeleteConfirmDescription
                , confirmLabel = I18n.t env.language TidCustomFoodConfirmDelete
                , pendingLabel = I18n.t env.language TidCustomFoodDeleting
                , onCancel = Send CustomFoodEvent.CancelDelete
                , onConfirm = Send CustomFoodEvent.ConfirmDelete
                }
                { pending = page.deleting, error = Nothing }
            )

    else
        Nothing


loadedView : Env -> CustomFoodView -> NutritionView -> Element (Action CustomFoodEvent)
loadedView env page nutrition =
    UiCommon.stableColumn [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        (Feedback.maybeErrorBanner env.theme page.error
            :: [ Product.foodHeader env
                    { name = page.name
                    , dominant = nutrition.dominant
                    , brand = page.brand
                    , tags = page.tags
                    }
               , Nutrients.nutritionCard env nutrition
               ]
            ++ sourceView env page
            ++ (if page.editable then
                    [ bottomActionsView env ]

                else
                    []
               )
        )


{-| Tells values copied from a web page from the user's own.
-}
sourceView : Env -> CustomFoodView -> List (Element msg)
sourceView env page =
    case ( page.sourceUrl, page.sourceLabel ) of
        ( Just url, Just host ) ->
            [ Element.el [ Element.width Element.fill, UiCommon.testId "food-source" ]
                (Surface.card env.theme
                    [ Typography.mutedParagraph env.theme
                        (I18n.t env.language (TidChatFoundOnline host))
                    , UiPage.externalLink env.theme
                        { url = url, label = I18n.t env.language TidChatOpenPage }
                    ]
                )
            ]

        _ ->
            []


bottomActionsView : Env -> Element (Action CustomFoodEvent)
bottomActionsView env =
    Button.bottomActionButtons env.device
        env.theme
        [ { label = I18n.t env.language TidTitleEditFood
          , onPress = Send CustomFoodEvent.Edit
          , tone = Button.Primary
          }
        , { label = I18n.t env.language TidCustomFoodDelete
          , onPress = Send CustomFoodEvent.Delete
          , tone = Button.Destructive
          }
        ]


{-| The page body below `UiPage.pageContainer`. The category chip row is an
over-approximation: custom foods may have no categories, in which case the
loaded header section has no body region and the blocks below shrink upward.
The header band itself and the title line stay stable; nutrition and actions
below the variable category row are not part of the contract.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Surface.section env.theme
            { header = Just (customFoodHeaderSkeleton env.theme)
            , body = [ Skeleton.categoryChipRow env.theme { count = 3 } ]
            , footer = Nothing
            }
        , Nutrients.skeletonCard env
        , Skeleton.bottomActions env.theme { count = 2 }
        ]


{-| Mirrors `Product.foodHeader`: a 4x24 macro dot, a 23px title line
(`Typography.truncatedHeader` measures 23px for its 22px paragraph) and a 17px
single-line meta subtitle.
-}
customFoodHeaderSkeleton : Theme -> Element msg
customFoodHeaderSkeleton theme =
    Skeleton.pageHeader
        { leading = Just (Skeleton.dot theme)
        , title =
            Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeSectionTitle
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
            ]
        , actions = []
        }
